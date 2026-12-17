import Foundation
import os
import YTMCore

/// Only `PlayerController.recordPlay` calls it, so a play is recorded in one place.
@MainActor final class PlayRecorder {
    private let history: LocalHistory
    private let replay: ReplayStore
    private let settings: SettingsStore
    private let music: any MusicService
    private let scrobbling: [any Scrobbling]
    private let lastFM: any Loving
    /// Loves waiting their turn, one per song as only its latest matters
    private var loves: [(track: Track, loved: Bool)] = []
    private var loving: Task<Void, Never>?
    private var scrobbler = Scrobbler()
    /// Set while the play is reported to YouTube.
    private var watch: WatchReport?
    /// In local history so it may reach Replay, cleared if history pauses as it counts
    private var kept = false
    /// Debounce before sending `nowPlaying` scrobble updates so rapid skipping fires nothing
    var nowPlayingDelay = Duration.seconds(4)
    private var nowPlayingPending: Task<Void, Never>?
    /// Kept across pause and resume so pausing before `nowPlayingDelay` doesn't drop the update for good
    private var pendingNowPlayingTrack: Track?

    var heardSeconds: Double { scrobbler.heardSeconds }
    /// Set while Replay's soundtrack plays, so none of it reaches history, Replay, YouTube or scrobblers
    var suspended = false
    /// Fires whenever a play is recorded so History invalidates its short-lived cache
    var onRecord: (() -> Void)?

    init(history: LocalHistory, replay: ReplayStore, settings: SettingsStore, music: any MusicService, scrobbling: [any Scrobbling], lastFM: any Loving) {
        self.history = history
        self.replay = replay
        self.settings = settings
        self.music = music
        self.scrobbling = scrobbling
        self.lastFM = lastFM
    }

    isolated deinit {
        nowPlayingPending?.cancel()
    }

    /// Cancels a pending debounced `nowPlaying` update, as on skip, stop or new play
    func cancelNowPlaying() {
        guard !suspended else { return }
        nowPlayingPending?.cancel()
        nowPlayingPending = nil
        pendingNowPlayingTrack = nil
    }

    /// Stops the timer while paused or restarting, keeping the unsent track so resuming can send it
    func pauseNowPlaying() {
        guard !suspended else { return }
        nowPlayingPending?.cancel()
        nowPlayingPending = nil
    }

    /// Re-arms an unsent `nowPlaying` update after a pause or a restart of the same play
    func resumeNowPlaying() {
        guard !suspended, nowPlayingPending == nil, let track = pendingNowPlayingTrack else { return }
        armNowPlaying(track)
    }

    /// `reportToYouTube` adds the song to the account's history so recommendations and Listen again follow, false while history is paused, so only scrobbling hears of it
    /// The last play's time goes first, as gapless, repeat and restart never stop
    /// Sub-second watch-time pings are dropped when moving on to another track, avoiding request storms on skips
    private static let minimumSkipWatchSeconds = 1.0

    func record(_ track: Track, reportToYouTube: Bool, paused: Bool, onScreen: Bool) {
        guard !suspended else { return }
        onRecord?()
        let sendFinal = reportToYouTube && (watch?.hasSent == true || (watch?.watchedSeconds ?? 0) >= Self.minimumSkipWatchSeconds)
        flushWatch(.last, paused: paused, reporting: sendFinal, onScreen: onScreen)
        kept = !settings.value.historyPaused
        if kept { history.record(track) }
        scrobbler.start(track, countsAfter: Double(settings.value.playCountsAfter), scrobblePercent: settings.value.scrobblePercent)
        scheduleNowPlaying(track, paused: paused)
        guard reportToYouTube else { return }
        let music = music
        let started = ContinuousClock.now
        watch = WatchReport(started: started)
        Task { [weak self] in
            let result = await Result { try await music.reportPlay(videoId: track.id) }
            guard let self, watch?.started == started else { return }
            switch result {
            case .success(let ping?): watch?.answered(ping)
            case .success(nil): watch = nil
            case .failure(let error):
                Logger.playback.warning("could not add a play to the YouTube history: \(sentence(for: error), privacy: .public)")
                watch = nil
            }
        }
    }

    /// Lets the song into Speed dial, then scrobbles it, once enough of its `length` seconds has been heard, and
    /// sends its watch time when due.
    func heard(position: Double, length: Double, speed: Double, reporting: Bool) {
        guard !suspended else { return }
        let now = ContinuousClock.now
        if watch != nil {
            watch?.tick(position: position, speed: speed, at: now)
            flushWatch(.due, paused: false, reporting: reporting, onScreen: true, at: now)
        }
        let (heard, scrobble) = scrobbler.heard(position: position, length: length, speed: speed, at: now)
        if let heard, kept {
            history.markHeard(heard.id)
            addToReplay(plays: 1)
        }
        guard let play = scrobble, !play.track.isEpisode else { return }
        for service in scrobbling where service.isConnected {
            Task { await service.scrobble(play.track, startedAt: play.startedAt) }
        }
    }

    /// Mirrors a like onto Last.fm's loves when the setting's on, episodes left out as for scrobbles
    /// One at a time, so a quick like and unlike reach Last.fm in that order
    func love(_ track: Track, _ loved: Bool) {
        guard settings.value.lastFMLove, !track.isEpisode else { return }
        if let index = loves.firstIndex(where: { $0.track.id == track.id }) {
            loves[index].loved = loved
        } else {
            loves.append((track, loved))
        }
        guard loving == nil else { return }
        let lastFM = lastFM
        loving = Task { [weak self] in
            while let next = self?.nextLove() {
                await lastFM.love(next.track, next.loved)
            }
        }
    }

    private func nextLove() -> (track: Track, loved: Bool)? {
        guard !loves.isEmpty else {
            loving = nil
            return nil
        }
        return loves.removeFirst()
    }

    /// Without `reporting`, signed out or with the YouTube history off, the play's watch time is dropped.
    /// Quitting mid-song loses what was heard since the last ping, as on Windows.
    func flushWatch(_ flush: WatchReport.Flush, paused: Bool, reporting: Bool, onScreen: Bool, at now: ContinuousClock.Instant = .now) {
        guard !suspended else { return }
        // Replay takes the play's time on pause and end
        if flush != .due { addToReplay(plays: 0) }
        // Off screen suspension comes before a waiting write
        if paused, !onScreen { replay.saveNow() }
        guard reporting else {
            watch = nil
            return
        }
        let sending = watch?.flush(flush, paused: paused, at: now)
        if flush == .last { watch = nil }
        guard let sending else { return }
        let music = music
        Task {
            do {
                try await music.reportWatchTime(sending.ping, sending.watched)
            } catch {
                Logger.playback.debug("could not report the watch time: \(sentence(for: error), privacy: .public)")
            }
        }
    }

    func seeked() {
        guard !suspended else { return }
        watch?.seeked()
        scrobbler.seeked()
    }

    /// The play once it counts, then its time on pause, end and leaving the foreground
    func addToReplay(plays: Int) {
        // Taken first so time heard with history paused is dropped
        guard let taken = scrobbler.takeHeard(), kept, !taken.track.isEpisode else { return }
        guard !settings.value.historyPaused else {
            // A dropped play keeps none of its time
            if plays > 0 { kept = false }
            return
        }
        guard plays > 0 || taken.seconds > 0 else { return }
        replay.add(taken.track, plays: plays, seconds: taken.seconds, startedAt: taken.startedAt)
    }

    /// An old play's URL never goes out with another account's cookie.
    func forgetWatch() {
        watch = nil
    }

    private func scheduleNowPlaying(_ track: Track, paused: Bool) {
        cancelNowPlaying()
        guard !track.isEpisode, scrobbling.contains(where: \.isConnected) else { return }
        if nowPlayingDelay <= .zero {
            sendNowPlaying(track)
            return
        }
        pendingNowPlayingTrack = track
        guard !paused else { return }
        armNowPlaying(track)
    }

    private func armNowPlaying(_ track: Track) {
        let delay = nowPlayingDelay
        nowPlayingPending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, pendingNowPlayingTrack?.id == track.id else { return }
            nowPlayingPending = nil
            pendingNowPlayingTrack = nil
            sendNowPlaying(track)
        }
    }

    private func sendNowPlaying(_ track: Track) {
        // A task each, so one service's slow answer holds up no other
        for service in scrobbling where service.isConnected {
            Task { await service.nowPlaying(track) }
        }
    }
}
