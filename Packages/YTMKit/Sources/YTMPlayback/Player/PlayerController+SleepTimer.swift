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
    /// A timed sleep fades out over its last half minute
    static let sleepFadeSeconds = 30.0
    /// Twice a second is plenty, the sound unit glides between steps
    private static let sleepFadeStep = 0.5

    /// Nil turns it off.
    public func setSleepTimer(_ timer: SleepTimer?) {
        if timer == nil, sleepTimer == nil, sleepWait == nil, audio.fade == 1 { return }
        sleepWait?.cancel()
        sleepWait = nil
        // A fade under way ends here, back at full
        if audio.fade != 1 { audio.fade = 1 }
        let normalised: SleepTimer? = if case .songs(let left) = timer { .songs(max(left, 1)) } else { timer }
        if sleepTimer != normalised { sleepTimer = normalised }
        if case .at(let date) = normalised {
            sleepWait = Task { [weak self] in
                let lead = date.timeIntervalSinceNow - Self.sleepFadeSeconds
                if lead > 0 { try? await Task.sleep(for: .seconds(lead), tolerance: .seconds(1)) }
                // Set from the time left, so a late wake just catches up
                var left = date.timeIntervalSinceNow
                while left > 0, !Task.isCancelled {
                    if let self, isPlaying, castLink == nil {
                        let target = Self.sleepFade(left: left)
                        if audio.fade != target { audio.fade = target }
                    }
                    try? await Task.sleep(for: .seconds(min(left, Self.sleepFadeStep)), tolerance: .milliseconds(50))
                    left = date.timeIntervalSinceNow
                }
                guard let self, !Task.isCancelled else { return }
                sleepTimer = nil
                // Later means the app was suspended, so paused, a Play since is the user's
                if date.timeIntervalSinceNow > -Self.sleepLateness {
                    noteStorySleepTimerFired()
                    if isPlaying { setPaused(true) }
                }
                // After the pause, so the engine's already silenced when the level comes back
                if audio.fade != 1 { audio.fade = 1 }
                forgetInterruptionResume()
                forgetCarryOn()
            }
        }
        // `updateGapless` then queues nothing, so the song ends with `.finished`.
        if sleepTimer == .endOfSong { dropQueuedNext() }
        // Stops or starts the lookups of where the songs are sung, as the next will or won't play.
        prefetchSung()
    }

    /// Squared, as it sounds like a steadier fade than the plain level
    static func sleepFade(left: Double) -> Float {
        let share = Float(min(max(left / sleepFadeSeconds, 0), 1))
        return share * share
    }

    /// Play or a skip mid-fade means they're awake, so the timer goes and the level comes back
    func wakeFromSleepFade() {
        guard !isPlayingStorySoundtrack else { return }
        if audio.fade < 1 { setSleepTimer(nil) }
    }

    /// Never below one, so skipping the last song moves the stop on
    func countSleepSong() {
        guard !isPlayingStorySoundtrack else { return }
        if case .songs(let left) = sleepTimer, left > 1 { sleepTimer = .songs(left - 1) }
    }

    /// Moves on, or stops on the timer's last song as at the queue's end
    func songEnded() {
        guard !isPlayingStorySoundtrack, sleepTimer == .endOfSong else {
            countSleepSong()
            return next(user: false)
        }
        sleepTimer = nil
        stop()
    }

    /// Ends a song count so it isn't left armed for the next play
    func stopAtQueueEnd() {
        if !isPlayingStorySoundtrack, case .songs = sleepTimer { sleepTimer = nil }
        stop()
    }
}
