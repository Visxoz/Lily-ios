import Foundation
import YTMCore

/// Only time played through counts towards a play or a scrobble, so seeks and stalls add nothing.
struct Scrobbler {
    private struct Listening {
        let track: Track
        let startedAt: Date
        /// The `playCountsAfter` setting as the play started
        let countsAfter: Double
        /// The `scrobblePercent` setting as the play started
        let scrobblePercent: Int
        var heard = 0.0
        /// Time spent listening that Replay hasn't taken, unlike `heard` by the clock rather than the song
        var untaken = 0.0
        /// Heard long enough for Speed dial.
        var counted = false
        var scrobbled = false
        var lastTick: (position: Double, at: ContinuousClock.Instant)?
    }

    private var playing: Listening?

    var heardSeconds: Double { playing?.heard ?? 0 }

    /// Forward by no more than the song time `elapsed` plays at `speed`, so a seek adds nothing while a delayed tick
    /// loses nothing, as the sound plays on its own thread.
    static func playedThrough(moved: Double, elapsed: Duration, speed: Double) -> Double {
        moved > 0 && moved <= (elapsed + PlayerController.tick).seconds * speed ? moved : 0
    }

    /// Speed dial's rule, `after` seconds or half a shorter song
    static func playCounts(heard: Double, length: Double, after: Double) -> Bool {
        heard >= (length > 0 ? min(after, length / 2) : after)
    }

    /// Last.fm's rule, which ListenBrainz shares, the song is over 30 seconds and `percent` of it or four minutes has played.
    static func counts(heard: Double, length: Double, percent: Int) -> Bool {
        length > 30 && heard >= min(length * Double(percent) / 100, 240)
    }

    mutating func start(_ track: Track, countsAfter: Double, scrobblePercent: Int) {
        playing = Listening(track: track, startedAt: .now, countsAfter: countsAfter, scrobblePercent: scrobblePercent)
    }

    /// `heard` is the song once its play counts for Speed dial, `scrobble` the play once it counts for scrobbling,
    /// each once, while Replay's time keeps counting
    mutating func heard(
        position: Double, length: Double, speed: Double, at now: ContinuousClock.Instant = .now
    ) -> (heard: Track?, scrobble: (track: Track, startedAt: Date)?) {
        guard var listening = playing else { return (nil, nil) }
        if let last = listening.lastTick {
            let played = Self.playedThrough(moved: position - last.position, elapsed: now - last.at, speed: speed)
            listening.heard += played
            listening.untaken += played / speed
        }
        listening.lastTick = (position, now)
        var heard: Track?
        if !listening.counted, Self.playCounts(heard: listening.heard, length: length, after: listening.countsAfter) {
            listening.counted = true
            heard = listening.track
        }
        var scrobble: (track: Track, startedAt: Date)?
        if !listening.scrobbled, Self.counts(heard: listening.heard, length: length, percent: listening.scrobblePercent) {
            listening.scrobbled = true
            scrobble = (listening.track, listening.startedAt)
        }
        playing = listening
        return (heard, scrobble)
    }

    /// Else a seek while paused passes for time played
    mutating func seeked() {
        playing?.lastTick = nil
    }

    /// Once the play counts, seconds since last taken, its start naming the month
    mutating func takeHeard() -> (track: Track, seconds: Double, startedAt: Date)? {
        guard var listening = playing, listening.counted else { return nil }
        let seconds = listening.untaken
        listening.untaken = 0
        playing = listening
        return (listening.track, seconds, listening.startedAt)
    }
}

extension Duration {
    var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) * 1e-18
    }
}
