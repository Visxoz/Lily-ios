import Testing
@testable import YTMAudio

struct AutomixVoicesTests {
    private static let steady = analysed(stereo(6) { _ in 0.25 })

    @Test func preservesAShortFinalWordWhenOnlyLyricsAreAvailable() {
        let rate = Fixtures.rate
        let window = Self.steady
        func blend(_ last: Range<Double>, opening: Double) -> Automix.Mix {
            let lyrics = Sung(current: [last], next: [opening..<3])
            let voices = Automix.Voices(lyrics, tail: window, intro: window, tailEnd: 30, introStart: 0, rate: rate)
            return plan(window, window, voices: voices)
        }
        let short = blend(29.75..<30, opening: 1.5)
        #expect(short.start + short.frames == window.frames)
        #expect(short.frames <= Int(1.5 * rate))
        #expect(blend(24..<30, opening: 1.5).frames == Int(3 * rate))
        #expect(blend(29.75..<30, opening: 0).frames == Int(PlaybackEngine.fadeInSeconds * rate))
    }

    @Test(arguments: [44_100.0, 48_000.0, 96_000.0])
    func acceptsAnExactLyricBoundaryButNotOneSampleEarlier(rate: Double) {
        let tail = Self.steady.scaled(by: rate / Fixtures.rate)
        var intro = tail
        intro.cues = MusicCues(seconds: 6, vocals: [], bass: [], drums: [], phrases: [])
        intro.voice = .unsung
        let lyrics = Sung(current: [184.65..<184.9], next: [2..<3])
        let voices = Automix.Voices(lyrics, tail: tail, intro: intro, tailEnd: 185, introStart: 0.5, rate: rate)
        let end = Double(tail.frames)
        let start = end - 1.6 * rate
        #expect(voices.apart(tail: end, out: { $0 - start }, into: { $0 }, rate: rate))
        #expect(!voices.apart(tail: end, out: { $0 - start + 1 }, into: { $0 }, rate: rate))
        #expect(voices.cost(tail: end, start: start, frames: 1.5 * rate, decks: nil, rate: rate) != nil)
        #expect(voices.cost(tail: end, start: start, frames: 1.5 * rate - 1, decks: nil, rate: rate) == nil)
    }

    @Test func separatesTouchingWordsFromAOneFrameOverlapDuringTheTempoRamp() throws {
        let clock = Automix.TempoClock(first: 0, outPeriod: 26_400, inPeriod: 22_000, rampFrom: 0, rampTo: 12, end: 16)
        let decks = try #require(clock.decks)
        // The midpoint of the ramp is output frame 144,000 on both decks.
        func cost(ending: Double) -> Double? {
            let singing = Automix.Singing(out: [100_000..<ending], into: [126_000..<160_000], intro: 400_000)
            return Automix.Voices(singing: singing).cost(
                tail: 480_000, start: 48_000, frames: clock.frames.rounded(), decks: decks, rate: Fixtures.rate
            )
        }
        #expect(cost(ending: 199_200) != nil)
        #expect(cost(ending: 199_201) == nil)
    }

    @Test func skipsHeldLineSlackForWordTimedLyricsAndClampsNegativeOffsets() {
        let rate = Fixtures.rate
        let window = Self.steady
        func voices(_ current: [Range<Double>], exactEnds: [Bool]? = nil, tailEnd: Double = 30) -> Automix.Voices {
            Automix.Voices(
                Sung(current: current, next: [1.5..<3], currentExactEnds: exactEnds),
                tail: window, intro: window, tailEnd: tailEnd, introStart: 0, rate: rate
            )
        }
        let wordTimed = voices([24..<30], exactEnds: [true])
        #expect(!wordTimed.timed)
        #expect(plan(window, window, voices: wordTimed).frames <= Int(1.5 * rate))

        // `exactEnds` follows whichever span lands at `tailEnd`, whether it's exact or held.
        #expect(!voices([20..<28, 31..<34], exactEnds: [true, false]).timed)
        #expect(voices([20..<28, 31..<34], exactEnds: [false, true]).timed)
        #expect(voices([10..<15, 20..<28], exactEnds: [true, false]).timed)

        // Negative lyric offsets and short clipped lines at `tailEnd` shouldn't get held-line slack.
        #expect(!voices([-2..<0.2], tailEnd: 0.2).timed)
        #expect(!voices([29.5..<35]).timed)
    }

    @Test func trimsSilentEdgeVocalRangesWhenDistantLyricsExistOrOnlyTailScanArrived() {
        let rate = Fixtures.rate
        var window = analysed(noise(8) { (2..<6).contains($0) ? 1 : 0.001 })
        window.cues = MusicCues(seconds: 8, vocals: [0..<8], bass: [], drums: [], phrases: [], detail: .phrases, confidentOpening: true)
        window.voice = window.cues?.voice(rate: rate, frames: window.frames)

        // Lyrics far from the edges shouldn't stop us trimming the quiet ends.
        let withDistant = Automix.Voices(
            Sung(current: [2..<3], next: [5..<6]),
            tail: window, intro: window, tailEnd: 8, introStart: 0, rate: rate
        )
        #expect(!withDistant.pickup)
        let distantFirst = withDistant.first ?? 0
        #expect(distantFirst > rate && distantFirst < 2.5 * rate)
        #expect((withDistant.quietTail ?? 0) > rate)

        // Tail boundary trimming still runs before the incoming scan finishes.
        var unmodelled = window
        unmodelled.cues = nil
        unmodelled.voice = nil
        let partialTail = Automix.Voices(Sung(), tail: window, intro: unmodelled, tailEnd: 8, introStart: 0, rate: rate)
        #expect((partialTail.quietTail ?? 0) > rate)

        // With only the incoming scan back, the tail keeps its lyric slack and the intro still trims its quiet start.
        let partialIntro = Automix.Voices(
            Sung(current: [2..<8], next: [4..<5]),
            tail: unmodelled, intro: window, tailEnd: 8, introStart: 0, rate: rate
        )
        #expect(partialIntro.timed && !partialIntro.pickup)
        let partialFirst = partialIntro.first ?? 0
        #expect(partialFirst > rate && partialFirst < 2.5 * rate)
    }

    @Test func clampsRunawayHeldLineEnd() {
        let rate = Fixtures.rate
        var tail = Self.steady
        tail.cues = MusicCues(seconds: 6, vocals: [1..<3], bass: [], drums: [], phrases: [])
        tail.voice = tail.cues?.voice(rate: rate, frames: tail.frames)
        var intro = Self.steady
        intro.cues = MusicCues(seconds: 6, vocals: [], bass: [], drums: [], phrases: [])
        intro.voice = .unsung

        // A held line running past `tailEnd` still trims back from `tailEnd` by `sungSlackSeconds`.
        let voices = Automix.Voices(
            Sung(current: [176..<182], next: nil),
            tail: tail, intro: intro, tailEnd: 180, introStart: 0, rate: rate
        )
        #expect((voices.quietTail ?? 0) >= rate)
    }
}
