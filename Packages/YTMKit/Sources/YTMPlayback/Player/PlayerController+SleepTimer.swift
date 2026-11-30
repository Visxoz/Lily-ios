import Foundation

public enum SleepTimer: Equatable, Sendable {
    /// Pauses then.
    case at(Date)
    /// Stops as the last of this many songs ends, counting the playing one
    case songs(Int)

    /// Stops as the playing song ends instead of moving on
    public static let endOfSong = songs(1)
}

extension PlayerController {
    /// How late a timed sleep may wake and still pause.
    private static let sleepLateness = 5.0

    /// Nil turns it off.
    public func setSleepTimer(_ timer: SleepTimer?) {
        sleepWait?.cancel()
        sleepWait = nil
        if case .songs(let left) = timer { sleepTimer = .songs(max(left, 1)) } else { sleepTimer = timer }
        if case .at(let date) = timer {
            sleepWait = Task { [weak self] in
                try? await Task.sleep(for: .seconds(date.timeIntervalSinceNow), tolerance: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                sleepTimer = nil
                // Later means the app was suspended, so paused: a Play since is the user's.
                if isPlaying, date.timeIntervalSinceNow > -Self.sleepLateness { setPaused(true) }
                forgetInterruptionResume()
                forgetCarryOn()
            }
        }
        // `updateGapless` then queues nothing, so the song ends with `.finished`.
        if sleepTimer == .endOfSong { dropQueuedNext() }
        // Stops or starts the lookups of where the songs are sung, as the next will or won't play.
        prefetchSung()
    }

    /// Never below one, so skipping the last song moves the stop on
    func countSleepSong() {
        if case .songs(let left) = sleepTimer, left > 1 { sleepTimer = .songs(left - 1) }
    }

    /// Moves on, or stops on the timer's last song as at the queue's end
    func songEnded() {
        guard sleepTimer == .endOfSong else {
            countSleepSong()
            return next(user: false)
        }
        sleepTimer = nil
        stop()
    }

    /// Ends a song count so it isn't left armed for the next play
    func stopAtQueueEnd() {
        if case .songs = sleepTimer { sleepTimer = nil }
        stop()
    }
}
