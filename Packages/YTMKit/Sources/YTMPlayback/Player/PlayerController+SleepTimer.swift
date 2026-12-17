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
        let wasEnding = sleepTimer == .endOfSong
        // A fade under way ends here, back at full
        if audio.fade != 1 { audio.fade = 1 }
        let normalised: SleepTimer? = if case .songs(let left) = timer { .songs(max(left, 1)) } else { timer }
        if sleepTimer != normalised { sleepTimer = normalised }
        scheduleSleep()
        if sleepTimer == .endOfSong {
            dropQueuedNext()
            cancelPrefetchNext()
            cancelPrefetchLyrics(except: current?.id)
            prefetcher.cancelPending(except: prefetcher.guess)
        } else if wasEnding, playback.started {
            return prefetchNext()
        }
        prefetchSung()
    }

    /// Paused or casting, only the deadline matters. A local resume picks the fade up where it's due.
    func scheduleSleep() {
        sleepWait?.cancel()
        sleepWait = nil
        guard case .at(let date) = sleepTimer else { return }
        let fades = isPlaying && castLink == nil
        sleepWait = Task { [weak self] in
            var left = date.timeIntervalSinceNow
            if fades, left > Self.sleepFadeSeconds {
                try? await Task.sleep(for: .seconds(left - Self.sleepFadeSeconds), tolerance: .seconds(1))
                left = date.timeIntervalSinceNow
            }
            while left > 0, !Task.isCancelled {
                if fades, let self {
                    let target = Self.sleepFade(left: left)
                    if audio.fade != target { audio.fade = target }
                }
                let step = fades ? min(left, Self.sleepFadeStep) : left
                try? await Task.sleep(for: .seconds(step), tolerance: .milliseconds(50))
                left = date.timeIntervalSinceNow
            }
            guard let self, !Task.isCancelled else { return }
            sleepWait = nil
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
