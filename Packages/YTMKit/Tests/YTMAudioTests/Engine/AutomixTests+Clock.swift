import Testing
@testable import YTMAudio

/// Into slower and faster tempi up to the widest gap met, and the same
private let tempi = [92.4, 117, 120, 124, 156]

/// 120 BPM into `bpm` over E4 R2 X2, the incoming's pickup 0.3 of a beat
private func clock(into bpm: Double) -> Automix.TempoClock {
    Automix.TempoClock(first: -0.3, outPeriod: 24_000, inPeriod: 60 / bpm * Fixtures.rate, rampFrom: 16, rampTo: 24, end: 32)
}

extension AutomixTests {
    @Test(arguments: tempi)
    func countsTheClockBothWays(bpm: Double) {
        let clock = clock(into: bpm)
        // Beats counted from frame 0 by the period alone, so the clock starts and ends where it says
        let counted = { (frames: Double) in
            let width = frames / 20_000
            return (0..<20_000).reduce(clock.first) { $0 + width / clock.period(at: (Double($1) + 0.5) * width) }
        }
        #expect(abs(counted(clock.frame(at: clock.rampTo)) - clock.rampTo) < 1e-6 && abs(counted(clock.frames) - clock.end) < 1e-6, "\(bpm)")
        for beats in [clock.rampFrom, clock.rampTo] {
            #expect(abs(clock.frame(at: beats.nextDown) - clock.frame(at: beats.nextUp)) < 1e-6, "\(bpm) at beat \(beats)")
        }
        for frame in [clock.rampStart, clock.rampEnd] {
            #expect(abs(clock.period(at: frame.nextDown) - clock.period(at: frame.nextUp)) < 1e-6, "\(bpm) at \(frame)")
        }
        // Frames per beat as the period says, through the ramp too, its ends bending more the wider the gap
        let h = 1e-4
        for beats in stride(from: 0.0, through: clock.end, by: 0.5) {
            let slope = (clock.frame(at: beats + h) - clock.frame(at: beats - h)) / (2 * h)
            #expect(abs(slope / clock.period(at: clock.frame(at: beats)) - 1) < 1e-5, "\(bpm) at beat \(beats)")
        }
    }

    @Test(arguments: tempi)
    func followsTheClockOnBothDecks(bpm: Double) throws {
        let clock = clock(into: bpm)
        let decks = try #require(clock.decks)
        for beats in stride(from: clock.first.rounded(.up), through: clock.end, by: 1) {
            let frame = clock.frame(at: beats)
            #expect(abs(decks.outgoing.songFrames(frame) - clock.outPeriod * (beats - clock.first)) < 1e-6, "\(bpm) at beat \(beats)")
            #expect(abs(decks.incoming.songFrames(frame) - clock.inPeriod * (beats - clock.first)) < 1e-6, "\(bpm) at beat \(beats)")
        }
    }

    @Test(arguments: tempi)
    func playsEachDeckAsItIsOffTheRamp(bpm: Double) throws {
        let clock = clock(into: bpm)
        let decks = try #require(clock.decks)
        for frame in Array(stride(from: 0, to: clock.rampStart, by: 1_001)) + [clock.rampStart] {
            #expect(decks.outgoing.songFrames(frame) == frame, "\(bpm) at \(frame)")
        }
        let ahead = decks.incoming.songFrames(clock.rampEnd) - clock.rampEnd
        for frame in [clock.rampEnd + 1, clock.rampEnd + Fixtures.rate, clock.frames] {
            #expect(abs(decks.incoming.songFrames(frame) - frame - ahead) < 1e-6, "\(bpm) at \(frame)")
        }
        #expect(decks.incoming.songFrames(1) - decks.incoming.songFrames(0) == clock.inPeriod / clock.outPeriod)
    }

    @Test(arguments: [0.0, -0.3])
    func rampsFromZeroLeadWithOrWithoutPickup(first: Double) throws {
        for bpm in tempi {
            let clock = Automix.TempoClock(first: first, outPeriod: 24_000, inPeriod: 60 / bpm * Fixtures.rate, rampFrom: 0, rampTo: 4, end: 8)
            let decks = try #require(clock.decks, "\(first), \(bpm)")
            for beats in stride(from: 0.0, through: clock.end, by: 1) {
                let frame = clock.frame(at: beats)
                #expect(abs(decks.outgoing.songFrames(frame) - clock.outPeriod * (beats - first)) < 1e-6, "\(first), \(bpm) at \(beats)")
                #expect(abs(decks.incoming.songFrames(frame) - clock.inPeriod * (beats - first)) < 1e-6, "\(first), \(bpm) at \(beats)")
            }
            // The incoming settles at speed 1 after the ramp
            let ahead = decks.incoming.songFrames(clock.rampEnd) - clock.rampEnd
            #expect(abs(decks.incoming.songFrames(clock.frames) - clock.frames - ahead) < 1e-6, "\(first), \(bpm)")
        }
        // A zero-length ramp is refused rather than building a degenerate stretch
        let degenerate = Automix.TempoClock(first: first, outPeriod: 24_000, inPeriod: 24_000, rampFrom: 0, rampTo: 0, end: 4)
        #expect(degenerate.decks == nil)
    }

    @Test func ordersLayouts() {
        let layouts = { (gap: Double, most: Int, detuned: Bool, outroBars: Double) in
            Automix.layouts(gap: gap, most: most, detuned: detuned, outroBars: outroBars).map(sizes)
        }
        #expect(layouts(1.6, 16, false, 0) == [[4, 2, 2], [3, 3, 2], [2, 4, 2], [1, 5, 2], [1, 6, 1], [1, 1, 2], [1, 2, 1], [0, 1, 1]])
        // The steepest ramps last, straight in over 2 bars up to 10 BPM and 4 up to 30, 8 bars up to 60
        #expect(layouts(10, 16, false, 0).last == [0, 1, 1] && layouts(10.1, 16, false, 0).last == [0, 3, 1])
        #expect(layouts(15.5, 16, false, 0) == [[4, 10, 2], [3, 11, 2], [2, 12, 2], [1, 13, 2], [1, 14, 1], [1, 6, 1], [0, 3, 1]])
        #expect(layouts(25, 16, false, 0) == [[4, 10, 2], [3, 11, 2], [2, 12, 2], [1, 13, 2], [1, 14, 1], [1, 6, 1], [0, 3, 1]])
        #expect(layouts(35, 16, false, 0) == [[1, 14, 1], [1, 6, 1]])
        #expect(layouts(7, 16, false, 0) == [[3, 3, 2], [2, 4, 2], [1, 5, 2], [1, 6, 1], [1, 2, 1], [0, 1, 1]], "8 bars where a gentle ramp fits them")
        #expect(layouts(7.8, 4, false, 0) == [[1, 2, 1], [0, 1, 1]])
        // Past 10 BPM 4 bars only fit straight in, and past 15 not under 5 BPM a bar, so first the 8 that do
        #expect(layouts(10, 4, false, 0) == [[1, 2, 1], [0, 1, 1]])
        #expect(layouts(10.1, 4, false, 0) == [[0, 3, 1]] && layouts(15, 4, false, 0) == [[0, 3, 1]])
        #expect(layouts(15.1, 4, false, 0) == [[1, 6, 1], [0, 3, 1]])
        #expect(layouts(30, 4, false, 0) == [[1, 6, 1], [0, 3, 1]])
        // The steepest 8 bars never pass the cap
        #expect(layouts(30.1, 4, false, 0).isEmpty)
        #expect(layouts(30.1, 8, false, 0) == [[1, 6, 1]] && layouts(60, 8, false, 0) == [[1, 6, 1]] && layouts(60.1, 8, false, 0).isEmpty)
        // Detuned never past the 16 bars of any other pair, so a ramp of 18 left out, zero-lead fallbacks appended last
        #expect(layouts(45, 16, true, 0) == [[1, 9, 1], [0, 9, 1]])
        #expect(layouts(1.6, 16, true, 0) == [[1, 1, 1], [0, 1, 1]])
        #expect(layouts(1.6, 16, true, 6) == [[4, 1, 1], [3, 1, 1], [2, 1, 1], [1, 1, 1], [0, 1, 1]])
        #expect(layouts(7.8, 4, true, 0) == [[1, 2, 1], [1, 4, 1], [0, 2, 1], [0, 4, 1]], "the shortest first, the cap not applied")
        #expect(
            layouts(7.8, 4, true, 7.5)
                == [[3, 4, 1], [5, 2, 1], [2, 4, 1], [4, 2, 1], [1, 4, 1], [3, 2, 1], [2, 2, 1], [1, 2, 1], [0, 4, 1], [0, 2, 1]]
        )
    }
}
