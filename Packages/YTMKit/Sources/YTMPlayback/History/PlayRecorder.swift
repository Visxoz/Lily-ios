import Foundation
import os
import YTMCore

/// Only `PlayerController.recordPlay` calls it, so a play is recorded in one place.
@MainActor final class PlayRecorder {
    private let history: LocalHistory
    private let settings: SettingsStore
    private let music: any MusicService
    private let scrobbling: [any Scrobbling]
    private var scrobbler = Scrobbler()
    /// Set while the play is reported to YouTube.
    private var watch: WatchReport?
    /// Whether the play under way went into the phone's history, the only case it's marked heard
    private var kept = false

    init(history: LocalHistory, settings: SettingsStore, music: any MusicService, scrobbling: [any Scrobbling]) {
        self.history = history
        self.settings = settings
        self.music = music
        self.scrobbling = scrobbling
    }

    /// `reportToYouTube` adds the song to the account's history, so its recommendations and Listen again follow what
    /// plays here too, then reports the time heard. Gapless, repeat and restarting start a play without stopping, so
    /// the last one's time goes first, and with history paused only scrobbling hears of it, as the caller passes no
    /// `reportToYouTube`
    func record(_ track: Track, reportToYouTube: Bool, paused: Bool) {
        flushWatch(.last, paused: paused, reporting: reportToYouTube)
        kept = !settings.value.historyPaused
        if kept { history.record(track) }
        scrobbler.start(track, countsAfter: Double(settings.value.playCountsAfter))
        // A task each, so one service's slow answer holds up no other.
        for service in scrobbling {
            Task { await service.nowPlaying(track) }
        }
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
        watch?.tick(position: position, speed: speed, at: .now)
        flushWatch(.due, paused: false, reporting: reporting)
        let (heard, scrobble) = scrobbler.heard(position: position, length: length, speed: speed)
        if let heard, kept { history.markHeard(heard.id) }
        guard let play = scrobble else { return }
        for service in scrobbling {
            Task { await service.scrobble(play.track, startedAt: play.startedAt) }
        }
    }

    /// Without `reporting`, signed out or with the YouTube history off, the play's watch time is dropped.
    /// Quitting mid-song loses what was heard since the last ping, as on Windows.
    func flushWatch(_ flush: WatchReport.Flush, paused: Bool, reporting: Bool) {
        guard reporting else {
            watch = nil
            return
        }
        let sending = watch?.flush(flush, paused: paused, at: .now)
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
        watch?.seeked()
    }

    /// An old play's URL never goes out with another account's cookie.
    func forgetWatch() {
        watch = nil
    }
}
