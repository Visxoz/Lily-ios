import Testing
@testable import YTMPlayback

/// The host clock is made up, so none of these wait on a real one
@Suite struct FillClockTests {
    /// Follows `song`, the audio clock by the host's, checking as often as asked. Returns how far the fill strayed
    /// at worst, each millisecond from `settled` on, and how often it was set going again
    private func follow(
        for seconds: Double, speed: Double = 1, settled: Double = 0.05, _ song: (Double) -> Double
    ) -> (worst: Double, runs: Int) {
        let start = 1_000.0
        var clock = FillClock(song(0), at: start)
        var worst = 0.0, runs = 0, now = 0.0
        while now < seconds {
            let next = min(now + clock.wait, seconds)
            while now < next {
                if now >= settled { worst = max(worst, abs(clock.run.time(at: start + now) - song(now))) }
                now += 0.001
            }
            let before = clock.run
            clock.follow(song(now), at: start + now, speed: speed)
            if clock.run != before { runs += 1 }
        }
        return (worst, runs)
    }

    @Test(arguments: [0.5, 1, 1.25, 2]) func aWholeSongRunsOnOnce(speed: Double) {
        let (worst, runs) = follow(for: 600, speed: speed) { 30 + $0 * speed }
        #expect(worst < 0.001)
        #expect(runs == 1)
    }

    /// Resume and a seek both leave the clock still until the sound is out
    @Test func waitsForTheSongToMove() {
        let late = { (at: Double) in 10 + max(at - 0.4, 0) }
        #expect(follow(for: 0.39, settled: 0, late).runs == 0)
        let (worst, runs) = follow(for: 5, late)
        #expect(worst < 0.04)
        #expect(runs == 1)
    }

    /// Within a check of each, as nothing says that they happened
    @Test(arguments: [-60, -2, 2.0]) func followsAJump(by seconds: Double) {
        let song = { (at: Double) in 100 + at + (at > 3 ? seconds : 0) }
        #expect(follow(for: 2.9, song).worst < 0.001)
        let (worst, runs) = follow(for: 8, settled: 3.15, song)
        #expect(worst < 0.001)
        #expect(runs == 2)
    }

    @Test func holdsThroughAStall() {
        let (worst, runs) = follow(for: 8, settled: 0.05) { 100 + min($0, 3) + max($0 - 5, 0) }
        #expect(worst < 0.11, "a check late at most")
        #expect(runs <= 4)
    }

    /// Automix's decks run a little off the song's own speed, and back
    @Test(arguments: [0.8, 0.95, 1.08, 1.2]) func keepsUpWithABlend(pace: Double) {
        let (worst, runs) = follow(for: 60) { 100 + $0 + (min(max($0, 10), 30) - 10) * (pace - 1) }
        #expect(worst < FillClock.drift + 0.021)
        #expect(runs <= 6)
    }

    /// Cast reports land a little off where the phone had run on to
    @Test func leavesSmallErrorsBe() {
        #expect(follow(for: 60) { 100 + $0 + ($0 > 20 ? 0.015 : 0) }.runs == 1)
    }

    /// A pause cancels the check, but the sleep it is in may be over already
    @Test(arguments: [true, false]) @MainActor func aCancelledCheckLeavesTheFillHeld(cancelled: Bool) async {
        let shown = await Task { @MainActor in
            var time = 10.0, shown = 0
            await FillClock.track(speed: 1, sleep: { _ in
                time += 0.03
                if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
            }, song: { time }, isDone: { _ in true }, show: { _ in shown += 1 })
            return shown
        }.value
        #expect(shown == (cancelled ? 0 : 1))
    }

    @Test func aWordFillsFromItsStartToItsEnd() throws {
        let run = moving(from: 10, at: 1_000, speed: 2)
        let word = FillSpan(start: 14, end: 15)
        let ahead = try #require(word.motion(in: run, at: 1_000))
        #expect(abs(ahead.begin - 1_002) < 1e-6 && abs(ahead.length - 0.5) < 1e-6)
        // Set going again halfway, it carries on rather than starting over
        let halfway = try #require(word.motion(in: run, at: 1_002.25))
        #expect(halfway == ahead)
        #expect(abs(word.fraction(at: run.time(at: 1_002.25)) - 0.5) < 1e-6)
        #expect(word.motion(in: run, at: 1_003) == nil, "full")
        #expect(word.motion(in: .held(at: 14.5), at: 1_000) == nil, "held")
        let nudged = try #require(word.motion(in: run.later(by: -1), at: 1_000))
        #expect(abs(nudged.begin - 1_002.5) < 1e-6)
    }

    @Test func wordsWithoutALengthLightAtOnce() throws {
        let run = moving(from: 10, at: 1_000, speed: 1)
        for word in [FillSpan(start: 12, end: 12), FillSpan(start: 12, end: 11)] {
            #expect(word.fraction(at: 11.9) == 0)
            #expect(word.fraction(at: 12) == 1)
            let motion = try #require(word.motion(in: run, at: 1_000))
            #expect(abs(motion.begin - 1_002) < 1e-6 && motion.length == 0)
        }
        #expect(FillSpan.lit.fraction(at: 0) == 1)
        #expect(FillSpan(start: 12, end: 14).after == FillSpan(start: 14, end: 14))
        #expect(FillSpan(start: 12, end: 11).after == FillSpan(start: 12, end: 12))
        for word in [FillSpan.lit, FillSpan(start: 12, end: .infinity), FillSpan(start: .nan, end: .nan)] {
            #expect(word.motion(in: run, at: 1_000) == nil, "nothing Core Animation can't time")
        }
    }

    private func moving(from time: Double, at host: Double, speed: Double) -> FillClock.Run {
        var clock = FillClock(time - speed, at: host - 1)
        clock.follow(time, at: host, speed: speed)
        return clock.run
    }
}
