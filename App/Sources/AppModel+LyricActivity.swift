import ActivityKit
import UIKit
import YTMCore

/// The lock screen's Live Activity, what it last showed and its waits
struct LyricFeed {
    var activity: Activity<LyricActivity>?
    var shown: LyricActivity.ContentState?
    var stale: Date?
    /// Swiped away, so it stays gone until the setting is turned off and on
    var dismissed = false
    /// When play last stopped, so a long pause hides the line and then ends it
    var idle: Date?
    /// The wait for the next line
    var tick: Task<Void, Never>?
    /// Updates go one after another and a newer one drops any still waiting
    var send: Task<Void, Never>?
    var sends = 0
}

extension AppModel {
    /// Shows the line being sung, once a line, starting the activity only in the foreground as iOS asks
    func showLyricActivity() {
        lyricFeed.tick?.cancel()
        lyricFeed.tick = nil
        if let phase = lyricFeed.activity?.activityState, phase != .active, phase != .stale {
            // Ended is iOS's eight hours, its card cleared now and a new one started the next time on screen
            if phase == .dismissed { lyricFeed.dismissed = true }
            endLyricActivity()
        }
        let wanted = settings.value.lyricsOnLockScreen
        if !wanted { lyricFeed.dismissed = false }
        if player.isPlaying { lyricFeed.idle = nil } else if lyricFeed.idle == nil { lyricFeed.idle = .now }
        // Kept through a short pause, as only the foreground can start another
        let ends = lyricFeed.idle.map { $0 + 15 * 60 }
        guard wanted, !lyricFeed.dismissed, let song = widgetShown, ends.map({ $0 > .now }) ?? true else {
            return endLyricActivity()
        }
        let lyrics: Lyrics? = if case .loaded(let found) = player.lyrics, found.isSynced { found } else { nil }
        let (offset, speed) = (player.lyricsPick.seconds, player.playbackSpeed)
        let timing = song.timing
        // From the widget's span, which already holds a seek the engine's clock hasn't caught up with
        let at = timing.map { min($0.paused ?? .now, $0.end).timeIntervalSince($0.start) * speed } ?? player.currentTime
        let index = lyrics?.lineIndex(at: at, offset: offset)
        let line = index.flatMap { lyrics?.lines[$0] }.flatMap { Lyrics.isBreak($0) ? nil : $0 }
        let state = LyricActivity.ContentState(title: song.title, artist: song.artist, line: line)
        var next: Date?
        if let lyrics, let timing, timing.paused == nil {
            let upcoming = index.map { $0 + 1 } ?? 0
            if upcoming < lyrics.starts.count {
                let due = timing.start + (lyrics.starts[upcoming] + offset) / speed
                if due < timing.end { next = due }
            }
        }
        // A little after the next line or the song's end, so a missed update hides the line rather than leave a wrong one
        let stale: Date? = if let idle = lyricFeed.idle {
            // A few minutes into a pause, as the app is soon suspended and cannot end it
            idle + 3 * 60
        } else if timing?.paused == nil {
            (next ?? timing?.end).map { $0 + 5 }
        } else {
            nil
        }
        let content = ActivityContent(state: state, staleDate: stale)
        if let activity = lyricFeed.activity {
            if state != lyricFeed.shown || stale != lyricFeed.stale {
                lyricFeed.sends += 1
                let (previous, generation, id) = (lyricFeed.send, lyricFeed.sends, activity.id)
                lyricFeed.send = Task { [weak self] in
                    await previous?.value
                    guard self?.lyricFeed.sends == generation else { return }
                    await Self.sendLyricActivity(id, content)
                }
            }
        } else {
            guard player.isPlaying, UIApplication.shared.applicationState == .active,
                  ActivityAuthorizationInfo().areActivitiesEnabled,
                  let started = try? Activity<LyricActivity>.request(attributes: LyricActivity(), content: content)
            else { return endLyricActivity() }
            lyricFeed.activity = started
        }
        (lyricFeed.shown, lyricFeed.stale) = (state, stale)
        if !player.feedsLyrics { player.feedsLyrics = true }
        guard let wake = next ?? ends else { return }
        // A floor, so two lines at one start can't spin
        lyricFeed.tick = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(wake.timeIntervalSinceNow, 0.1)))
            guard !Task.isCancelled else { return }
            self?.showLyricActivity()
        }
    }

    /// A last run's is taken on, so a launch in the background keeps it going, and any other ends
    func takeOverLyricActivity() {
        for activity in Activity<LyricActivity>.activities {
            if lyricFeed.activity == nil, activity.activityState == .active || activity.activityState == .stale {
                lyricFeed.activity = activity
            } else {
                Task { [id = activity.id] in await Self.sendLyricActivity(id, nil) }
            }
        }
    }

    private func endLyricActivity() {
        if player.feedsLyrics { player.feedsLyrics = false }
        guard let activity = lyricFeed.activity else { return }
        (lyricFeed.activity, lyricFeed.shown, lyricFeed.stale) = (nil, nil, nil)
        lyricFeed.sends += 1
        Task { [id = activity.id] in await Self.sendLyricActivity(id, nil) }
    }

    /// Activity isn't Sendable so only its id leaves the main actor, nil content ends it
    @concurrent nonisolated private static func sendLyricActivity(
        _ id: String, _ content: ActivityContent<LyricActivity.ContentState>?
    ) async {
        guard let activity = Activity<LyricActivity>.activities.first(where: { $0.id == id }) else { return }
        if let content { await activity.update(content) } else { await activity.end(nil, dismissalPolicy: .immediate) }
    }
}
