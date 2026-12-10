import ActivityKit
import Foundation
import SwiftUI
import UIKit
import YTMCore

/// The lock screen's Live Activity state, scheduling and pause cleanup
struct LyricFeed {
    var prepared = false
    var activityID: String?
    var shown: LyricActivity.ContentState?
    var stale: Date?
    var phase = ActivityState.active
    var lastSend: ContinuousClock.Instant?
    var lastAt: Double?
    var lastSong = -1
    var wasAdvancing = false
    /// Short settle window after a song switch or resume while the engine pins its clock
    var settlingUntil: ContinuousClock.Instant?
    /// Swiped away by the user, stays off until the setting toggles off and on
    var dismissed = false
    /// When playback paused, for pause expiry and stale dates
    var idle: Date?
    var isActive = false
    var isBackground = false
    var starting = false
    var startGeneration: UInt64 = 0
    var visibilityRetries = 0
    var timer: (any DispatchSourceTimer)?
    var backgroundTask = UIBackgroundTaskIdentifier.invalid
    let worker = LyricActivityWorker()
}

extension AppModel {
    private static let minLineTickGap = 0.8
    private static let settleWindow = Duration.milliseconds(1_500)
    private static let settleSyncGap = 0.5
    private static let maxSyncGap = 20.0
    private static let staleGrace = 8.0
    private static let unknownDurationStale = 30.0
    private static let pausedStale = 60.0
    private static let foregroundPauseLimit = 2.0 * 60
    private static let backgroundPauseLimit = 15.0
    private static let staleTolerance = 3.0
    private static let maxVisibilityRetries = 2

    /// Shows the sung line on the Lock Screen and Dynamic Island from the real audio clock
    func showLyricActivity(fromTick: Bool = false) {
        guard isRestored, lyricFeed.prepared else { return }
        cancelLyricTick()
        let wanted = settings.value.lyricsOnLockScreen
        if !wanted { lyricFeed.dismissed = false }
        if player.isPlaying {
            lyricFeed.idle = nil
            endLyricBackgroundTask()
        } else if lyricFeed.idle == nil {
            lyricFeed.idle = .now
        }
        let pauseLimit = lyricFeed.isBackground ? Self.backgroundPauseLimit : Self.foregroundPauseLimit
        let pauseEnds = lyricFeed.idle.map { $0 + pauseLimit }
        guard wanted, !lyricFeed.dismissed, let track = player.current, pauseEnds.map({ $0 > .now }) ?? true else {
            return endLyricActivity()
        }
        let at = currentPlaybackTime()
        let lyrics: Lyrics? = if case .loaded(let found) = player.lyrics, found.isSynced { found } else { nil }
        let speed = player.playbackSpeed > 0 && player.playbackSpeed.isFinite ? player.playbackSpeed : 1
        let advancing = player.isPlaying && !player.isBuffering
        if player.presentations != lyricFeed.lastSong || (advancing && !lyricFeed.wasAdvancing) {
            lyricFeed.settlingUntil = .now + Self.settleWindow
        }
        (lyricFeed.lastSong, lyricFeed.wasAdvancing) = (player.presentations, advancing)
        let cue = lyrics?.cue(at: at, offset: player.lyricsPick.seconds)
        let state = LyricActivity.ContentState(title: track.title, artist: track.artistNames, line: cue?.line)
        let nextDelay = advancing ? cue?.next.map { max(($0 - at) / speed, 0) } : nil
        let remainingToEnd: Double? = advancing && player.duration > 0 ? max((player.duration - at) / speed, 0) : nil
        let stale: Date? = if state.line == nil {
            nil
        } else if let idle = lyricFeed.idle {
            idle + Self.pausedStale
        } else if advancing {
            .now + (nextDelay ?? remainingToEnd ?? Self.unknownDurationStale) + Self.staleGrace
        } else if let kept = lyricFeed.stale, kept.timeIntervalSinceNow > Self.staleGrace {
            kept
        } else {
            .now + Self.pausedStale
        }
        let content = ActivityContent(state: state, staleDate: stale)
        if let id = lyricFeed.activityID {
            let needsSend = state != lyricFeed.shown || lyricFeed.phase == .stale
                || Self.staleShifted(from: lyricFeed.stale, to: stale)
            if needsSend {
                let wait = fromTick ? minLineWait() : 0
                if wait > 0.05 { return armLyricTimer(after: wait) }
                (lyricFeed.shown, lyricFeed.stale, lyricFeed.lastSend, lyricFeed.phase) = (state, stale, .now, .active)
                lyricFeed.worker.update(id: id, content: content)
            }
        } else {
            // Let a foreground start finish even if the user immediately locks the screen
            if lyricFeed.starting {
                if !player.isPlaying { endLyricActivity() }
                return
            }
            guard player.isPlaying, lyricFeed.isActive || UIApplication.shared.applicationState == .active,
                  ActivityAuthorizationInfo().areActivitiesEnabled
            else { return endLyricActivity() }
            return startLyricActivity(content: content, state: state, stale: stale)
        }
        if !player.feedsLyrics { player.feedsLyrics = true }
        scheduleNextLyricWake(
            advancing: advancing, fromTick: fromTick, at: at, nextDelay: nextDelay,
            hasLyrics: lyrics != nil, pauseEnds: pauseEnds
        )
    }

    /// Tracks scene transitions to start on return or arm background pause cleanup on exit
    func lyricActivitySceneChanged(_ phase: ScenePhase) {
        lyricFeed.isActive = phase == .active
        lyricFeed.isBackground = phase == .background
        if phase == .active {
            lyricFeed.visibilityRetries = 0
            endLyricBackgroundTask()
        }
        showLyricActivity()
    }

    /// Reconciles activities left by a past run without blocking widget launch writes
    func prepareLyricActivity() {
        let adopting = settings.value.lyricsOnLockScreen
            && (player.isPlaying || UIApplication.shared.applicationState == .background)
        lyricFeed.worker.reconcile(
            adopting: adopting,
            onState: { [weak self] id, phase in self?.lyricActivityPhaseChanged(id: id, phase: phase) },
            onComplete: { [weak self] snapshot in
                guard let self else { return }
                lyricFeed.prepared = true
                if let snapshot, lyricFeed.activityID == nil, !lyricFeed.starting {
                    (lyricFeed.activityID, lyricFeed.shown, lyricFeed.stale, lyricFeed.phase, lyricFeed.lastSend) = (
                        snapshot.id, snapshot.state, snapshot.stale, snapshot.phase, .now
                    )
                }
                showLyricActivity()
            }
        )
    }

    /// Ends the activity when a paused scene disconnects, as when swiped away while paused
    func endLyricActivityIfPaused() {
        guard !player.isPlaying else { return }
        lyricFeed.isActive = false
        lyricFeed.isBackground = true
        endLyricActivity()
    }

    /// Starts ending every Live Activity on app exit so it overlaps with Discord shutdown under one timeout
    func beginEndingLyricActivityOnTerminate(in group: DispatchGroup) {
        clearLyricFeed()
        lyricFeed.worker.beginEndingNow(in: group)
    }

    private func startLyricActivity(
        content: ActivityContent<LyricActivity.ContentState>,
        state: LyricActivity.ContentState,
        stale: Date?
    ) {
        lyricFeed.starting = true
        lyricFeed.startGeneration += 1
        let generation = lyricFeed.startGeneration
        lyricFeed.worker.start(
            content: content,
            onState: { [weak self] id, phase in self?.lyricActivityPhaseChanged(id: id, phase: phase) },
            onComplete: { [weak self] outcome in
                guard let self, lyricFeed.startGeneration == generation else { return }
                lyricFeed.starting = false
                switch outcome {
                case .started(let id):
                    (lyricFeed.activityID, lyricFeed.shown, lyricFeed.stale, lyricFeed.phase, lyricFeed.lastSend) = (
                        id, state, stale, .active, .now
                    )
                    lyricFeed.visibilityRetries = 0
                    if !player.feedsLyrics { player.feedsLyrics = true }
                    showLyricActivity()
                case .retryVisibility:
                    // Scene activation can lag SwiftUI's scenePhase by a turn
                    if lyricFeed.isActive, player.isPlaying, lyricFeed.visibilityRetries < Self.maxVisibilityRetries {
                        lyricFeed.visibilityRetries += 1
                        armLyricTimer(after: 0.2)
                    }
                case .failed:
                    endLyricActivity()
                }
            }
        )
    }

    private func scheduleNextLyricWake(
        advancing: Bool, fromTick: Bool, at: Double, nextDelay: Double?, hasLyrics: Bool, pauseEnds: Date?
    ) {
        if advancing {
            let stalledClock = fromTick && lyricFeed.lastAt == at
            let settling = lyricFeed.settlingUntil.map { $0 > .now } ?? false
            lyricFeed.lastAt = at
            if let nextDelay {
                let cap = settling || stalledClock ? Self.settleSyncGap : Self.maxSyncGap
                armLyricTimer(after: min(max(nextDelay, minLineWait(), stalledClock ? 0.25 : 0.05), cap))
            } else if settling, hasLyrics {
                // Gapless or repeat may still read the prior song's end until the first buffer pins
                armLyricTimer(after: 0.3)
            }
        } else if let ends = pauseEnds {
            lyricFeed.lastAt = nil
            if lyricFeed.isBackground, !keepLyricPauseTask() { return endLyricActivity() }
            armLyricTimer(after: max(ends.timeIntervalSinceNow, 0.5))
        } else {
            lyricFeed.lastAt = nil
        }
    }

    private func lyricActivityPhaseChanged(id: String, phase: ActivityState) {
        guard lyricFeed.activityID == id else { return }
        lyricFeed.phase = phase
        switch phase {
        case .active, .pending:
            break
        case .stale:
            if player.isPlaying { showLyricActivity() }
        case .dismissed:
            lyricFeed.dismissed = true
            endLyricActivity()
        case .ended:
            // System eight-hour limit, not user dismissal, so foreground play can start a fresh one
            endLyricActivity()
            showLyricActivity()
        @unknown default:
            break
        }
    }

    /// Holds brief background time while paused so quick resumes keep it, ending before suspension
    private func keepLyricPauseTask() -> Bool {
        guard lyricFeed.activityID != nil else { return false }
        if lyricFeed.backgroundTask != .invalid { return true }
        return beginLyricBackgroundTask("LyricActivityPause") { [weak self] in
            guard let self, lyricFeed.activityID != nil, !player.isPlaying, lyricFeed.isBackground else { return }
            clearLyricFeed(keepingBackgroundTask: true)
            lyricFeed.worker.endNow(timeout: 0.5)
        } != .invalid
    }

    @discardableResult
    private func beginLyricBackgroundTask(_ name: String, onExpire: @escaping @MainActor () -> Void = {}) -> UIBackgroundTaskIdentifier {
        endLyricBackgroundTask()
        let id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            onExpire()
            self?.endLyricBackgroundTask()
        }
        lyricFeed.backgroundTask = id
        return id
    }

    private func endLyricBackgroundTask(matching expected: UIBackgroundTaskIdentifier? = nil) {
        let current = lyricFeed.backgroundTask
        guard current != .invalid, expected == nil || current == expected else { return }
        UIApplication.shared.endBackgroundTask(current)
        lyricFeed.backgroundTask = .invalid
    }

    private func endLyricActivity() {
        let hadActivity = lyricFeed.activityID != nil || lyricFeed.starting
        let keepAssertion = hadActivity && lyricFeed.isBackground
        clearLyricFeed(keepingBackgroundTask: keepAssertion)
        guard hadActivity else { return }
        // Keep a background assertion until XPC ends the activity so suspension can't cut it short
        let assertion = keepAssertion
            ? (lyricFeed.backgroundTask != .invalid ? lyricFeed.backgroundTask : beginLyricBackgroundTask("LyricActivityEnd"))
            : .invalid
        lyricFeed.worker.end { [weak self] in
            if assertion != .invalid { self?.endLyricBackgroundTask(matching: assertion) }
        }
    }

    private func clearLyricFeed(keepingBackgroundTask: Bool = false) {
        lyricFeed.timer?.cancel()
        lyricFeed.timer = nil
        if !keepingBackgroundTask { endLyricBackgroundTask() }
        lyricFeed.startGeneration += 1
        lyricFeed.starting = false
        lyricFeed.activityID = nil
        lyricFeed.phase = .active
        (lyricFeed.shown, lyricFeed.stale, lyricFeed.lastSend, lyricFeed.lastAt, lyricFeed.settlingUntil) = (nil, nil, nil, nil, nil)
        if player.feedsLyrics { player.feedsLyrics = false }
    }

    private func armLyricTimer(after delay: Double) {
        let timer = lyricFeed.timer ?? makeLyricTimer()
        let ms = Int((min(max(delay, 0.05), 3_600) * 1_000).rounded())
        let leeway: DispatchTimeInterval = delay >= 4 ? .milliseconds(250) : .milliseconds(50)
        timer.schedule(deadline: .now() + .milliseconds(ms), repeating: .never, leeway: leeway)
    }

    private func makeLyricTimer() -> any DispatchSourceTimer {
        // Strict flag stops iOS from deferring locked-screen lyric wakes by seconds
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.showLyricActivity(fromTick: true) }
        }
        timer.resume()
        lyricFeed.timer = timer
        return timer
    }

    private func cancelLyricTick() {
        lyricFeed.timer?.schedule(deadline: .distantFuture)
    }

    private func minLineWait() -> Double {
        guard let last = lyricFeed.lastSend else { return 0 }
        let parts = (ContinuousClock.now - last).components
        let elapsed = Double(parts.seconds) + Double(parts.attoseconds) * 1e-18
        return max(Self.minLineTickGap - elapsed, 0)
    }

    private static func staleShifted(from old: Date?, to new: Date?) -> Bool {
        switch (old, new) {
        case (nil, nil): false
        case (let a?, let b?): abs(a.timeIntervalSince(b)) > staleTolerance
        default: true
        }
    }
}
