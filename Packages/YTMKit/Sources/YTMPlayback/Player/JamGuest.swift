import Foundation
import YTMCore

@MainActor final class JamGuest {
    var saved: PlayerController.SavedPlayback
    let play: PlayRecorder.SavedPlay
    var revision: UInt32?
    var entry: JamEntry?
    var state: JamState?
    var waiting: JamState?
    var predicted = false
    var ended = false
    var fetchedAhead = false
    var ticks = 0
    var lastCorrection: ContinuousClock.Instant?
    var lastResume: ContinuousClock.Instant?
    var starts = JamStarts()
    var artworkBudget = JamMinute(2 * JamMessage.queueLimit)
    var resync = JamBucket(burst: 1, everyMs: 5_000)
    var lookup: Task<Void, Never>?
    var ahead: Task<Track?, Never>?
    var aheadID: String?
    var preparing: Task<Void, Never>?
    var notices = JamBucket(burst: 1, everyMs: 2_000)
    var retry: Task<Void, Never>?
    var correction: Task<Void, Never>?
    var unanswered: Task<Void, Never>?
    var patience = Duration.seconds(2)

    init(saved: PlayerController.SavedPlayback, play: PlayRecorder.SavedPlay) {
        self.saved = saved
        self.play = play
    }

    func cancelAhead() {
        preparing?.cancel()
        preparing = nil
        ahead?.cancel()
        ahead = nil
        aheadID = nil
    }

    func forgetPause() {
        unanswered?.cancel()
        unanswered = nil
    }

    func cancelWork() {
        lookup?.cancel()
        lookup = nil
        cancelAhead()
        retry?.cancel()
        retry = nil
        correction?.cancel()
        correction = nil
    }

    isolated deinit {
        forgetPause()
        cancelWork()
    }
}

/// Reserve before a lookup, then count from the actual start if it plays
struct JamStarts {
    private var minute = JamMinute(20)
    private var next: Int64 = 0

    mutating func wait(at now: Int64) -> Int64 {
        let due = max(next, minute.nextMs)
        guard now >= 0, now >= due, minute.accept(at: now) else { return due - max(0, now) }
        started(at: now)
        return 0
    }

    mutating func started(at now: Int64) {
        minute.postponeLatest(to: now)
        next = min(Int64.max - 1_000, now) + 1_000
    }
}
