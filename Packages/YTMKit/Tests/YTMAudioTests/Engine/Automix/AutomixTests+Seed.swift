import Foundation
import Testing
@testable import YTMAudio

/// Logits of -5 with a peak of 4 at each frame given, 1 either side, as the model's are around a beat
private func logits(_ peaks: [Int]) -> [Float] {
    var logits = [Float](repeating: -5, count: BeatMel.windowFrames)
    for peak in peaks {
        logits[peak] = 4
        for side in [peak - 1, peak + 1] where logits.indices.contains(side) {
            logits[side] = max(logits[side], 1)
        }
    }
    return logits
}

/// Frames of beats `every` frames from `from`, numbered from 0, leaving out `missing`
private func beats(every: Int, from: Int, numbers: some Sequence<Int>, missing: Set<Int> = []) -> [Int] {
    numbers.filter { !missing.contains($0) }.map { from + $0 * every }
}

/// The seed's grid over its whole window in seconds
private func whole(_ seed: Automix.Seed?) -> Automix.Beats? {
    seed?.beats(rate: 1, from: 0, within: 30)
}

extension AutomixTests {
    @Test func picksTheModelsPeaksAsBeatThisDoes() {
        var logits = [Float](repeating: -5, count: 40)
        // A sixth of a frame late, a pair merged, one under 0, and one under a higher within 3 frames
        logits.replaceSubrange(9...11, with: [1, 3, 2])
        logits.replaceSubrange(19...22, with: [0, 2, 2, 0])
        logits[30] = -1
        logits[34] = 3
        logits[36] = 2
        let found = Automix.peaks(logits)
        let want = [10 + 1.0 / 6, 20.5, 34]
        #expect(found.count == want.count && zip(found, want).allSatisfy { abs($0 - $1) < 1e-9 }, "\(found)")
        // A logit of minus infinity beside a peak leaves it on its frame
        logits[33] = -.infinity
        #expect(Automix.peaks(logits).last == 34)
    }

    @Test func seedsAGridFromSteadyBeatsAndBars() throws {
        // 120 BPM from 0.14 s, a beat missed, a stray peak 0.6 of a beat on, bars from the third beat with one stray downbeat
        let beatFrames = (beats(every: 25, from: 7, numbers: 0..<60, missing: [11]) + [772]).sorted()
        let downbeats = beats(every: 25, from: 7, numbers: Array(stride(from: 2, to: 60, by: 4)) + [5])
        let seed = try #require(Automix.seed(beats: logits(beatFrames), downbeats: logits(downbeats)))
        let grid = try #require(whole(seed))
        #expect(abs(grid.period - 0.5) < 1e-9 && abs(grid.first - 0.14) < 1e-9 && !seed.times.contains(772 / 50.0), "\(grid)")
        #expect(abs((grid.downbeat ?? 0) - 1.14) < 1e-9, "\(grid)")
        // Given to a meter only where it heard six beats, from 0.14 s every 0.5 s
        #expect(seed.beats(rate: 1, from: 0, within: 3) != nil && seed.beats(rate: 1, from: 0, within: 2) == nil)
        // A downbeat heard before the first beat numbers back from it
        let late = beats(every: 25, from: 7, numbers: 1..<60)
        let early = beats(every: 25, from: 7, numbers: [0] + Array(stride(from: 3, to: 60, by: 4)))
        let numbered = try #require(whole(Automix.seed(beats: logits(late), downbeats: logits(early))))
        #expect(abs((numbered.downbeat ?? 0) - 1.64) < 1e-9, "\(numbered)")
    }

    @Test func seedsAGridThroughStretchesOfMissedBeats() throws {
        // A third of the gaps two beats long, as the model hears only every other beat for a while, bars from the
        // fourth beat, their downbeats there on beats it missed
        let missing = Set(stride(from: 11, through: 39, by: 2))
        let beatFrames = beats(every: 25, from: 7, numbers: 0..<60, missing: missing)
        let downbeats = beats(every: 25, from: 7, numbers: stride(from: 3, to: 60, by: 4))
        let seed = try #require(whole(Automix.seed(beats: logits(beatFrames), downbeats: logits(downbeats))))
        #expect(abs(seed.period - 0.5) < 1e-9 && abs(seed.first - 0.14) < 1e-9, "\(seed)")
        #expect(abs((seed.downbeat ?? 0) - 1.64) < 1e-9, "\(seed)")
        // Two stray peaks a beat apart about a missed beat, kept by neither neighbour
        let strays = (beats(every: 25, from: 7, numbers: 0..<60, missing: Set(stride(from: 5, through: 25, by: 2))) + [270, 294]).sorted()
        let past = try #require(Automix.seed(beats: logits(strays), downbeats: logits([])))
        let pastGrid = try #require(whole(past))
        #expect(abs(pastGrid.period - 0.5) < 1e-9 && abs(pastGrid.first - 0.14) < 1e-9 && !past.times.contains(5.4), "\(past)")
        // Most gaps two beats long, so a grid at 60 BPM doubled into the onsets' tempos, the lone beats after dropped
        let sparse = beats(every: 25, from: 7, numbers: 0..<60, missing: Set(stride(from: 1, through: 51, by: 2)))
        let half = try #require(Automix.seed(beats: logits(sparse), downbeats: logits([])))
        let halfGrid = try #require(whole(half))
        #expect(abs(halfGrid.period - 0.5) < 1e-9 && abs(halfGrid.first - 0.14) < 1e-9 && half.times.count == 27, "\(half)")
    }

    @Test func seedsAGridThroughJitterAndAnOffBeatFirstPeak() throws {
        // Each beat up to a frame early or late, the first 3 frames early and one mid-window 5 late, both dropped
        let jitter = [0, 1, 0, -1]
        let beatFrames = [4] + (1..<60).map { 7 + 25 * $0 + ($0 == 30 ? 5 : jitter[$0 % jitter.count]) }
        let seed = try #require(Automix.seed(beats: logits(beatFrames), downbeats: logits([])))
        let grid = try #require(whole(seed))
        let beats = (grid.first - 0.14) / 0.5
        #expect(abs(grid.period - 0.5) < 0.002 && abs(beats - beats.rounded()) < 0.02 && seed.times.count == 58, "\(grid)")
    }

    @Test func seedsNoGridFromTooFewOrUnsteadyBeats() throws {
        #expect(Automix.seed(beats: logits(beats(every: 25, from: 7, numbers: 0..<5)), downbeats: logits([])) == nil, "five beats")
        // Swung, 2 to 1 either way round, or a long gap off two beats
        for (first, second) in [(20, 31), (16, 8), (8, 16), (25, 56)] {
            let swung = (0..<30).map { 7 + (first + second) * ($0 / 2) + ($0 % 2) * first }
            #expect(whole(Automix.seed(beats: logits(swung), downbeats: logits([]))) == nil, "gaps of \(first) and \(second) frames")
        }
        // Downbeats on every beat of the bar in turn make no bar
        let steady = beats(every: 25, from: 7, numbers: 0..<60)
        let seed = try #require(whole(Automix.seed(beats: logits(steady), downbeats: logits(Array(steady.prefix(8))))))
        #expect(seed.downbeat == nil)
        // Nor do too few agreeing, five of nine, or six against the next beat's four
        for numbers in [[2, 6, 7], [2, 6, 10, 11, 13], [2, 6, 10, 14, 18, 3, 7, 4, 5], [2, 6, 10, 14, 18, 22, 3, 7, 11, 15]] {
            let few = try #require(whole(Automix.seed(beats: logits(steady), downbeats: logits(beats(every: 25, from: 7, numbers: numbers)))))
            #expect(few.downbeat == nil, "\(numbers)")
        }
    }

    @Test func seedsAGridWhereTheBeatFlipsPartWay() throws {
        // Heard on the off beat for 7 s until the drums come in, bars from their first beat
        let drums = beats(every: 26, from: 384, numbers: 0..<42)
        let bars = beats(every: 26, from: 384, numbers: stride(from: 0, to: 42, by: 4))
        let flipped = beats(every: 26, from: 7, numbers: 0..<14) + drums
        let grid = try #require(whole(Automix.seed(beats: logits(flipped), downbeats: logits(bars))))
        let off = [(7.68 - grid.first) / grid.period, (7.68 - (grid.downbeat ?? .nan)) / (4 * grid.period)]
        #expect(abs(grid.period - 0.52) < 1e-9 && off.allSatisfy { abs($0 - $0.rounded()) < 1e-6 }, "\(grid)")
        // Every other beat for 22 s then every one, too few gaps of either length alone
        let sparse = beats(every: 25, from: 7, numbers: 0..<60, missing: Set(stride(from: 1, to: 45, by: 2)))
        let doubled = try #require(whole(Automix.seed(beats: logits(sparse), downbeats: logits([]))))
        #expect(abs(doubled.period - 0.5) < 1e-9 && abs(doubled.first - 0.14) < 1e-9, "\(doubled)")
        // Another tempo before them is no half beat of theirs
        let changed = beats(every: 37, from: 7, numbers: 0..<20) + beats(every: 26, from: 730, numbers: 0..<29)
        #expect(whole(Automix.seed(beats: logits(changed), downbeats: logits([]))) == nil)
    }

    @Test func seedsNothingFromADriftingTempo() throws {
        // Gaps from 27 frames to 30 over the window, each 12 s steady enough alone
        let drifting = sequence(first: 7.0) { $0 + 27 + 3 * $0 / 1_500 }.prefix { $0 < 1_499 }.map { Int($0.rounded()) }
        #expect(Automix.seed(beats: logits(drifting), downbeats: logits([])) == nil)
        // From 22 to 30, too few gaps steady over the window, so its first 12 s alone show the drift
        let steep = sequence(first: 7.0) { $0 + 22 + 8 * $0 / 1_500 }.prefix { $0 < 1_499 }.map { Int($0.rounded()) }
        let seed = try #require(Automix.seed(beats: logits(steep), downbeats: logits([])))
        #expect(seed.beats(rate: 1, from: 0, within: 12) == nil)
        // 60 BPM wobbling 80 ms, within a tenth of its beat but not of the 120 BPM it folds to
        let wobble = (0..<30).map { Int((7 + 50 * Double($0) + 4 * sin(2 * .pi * Double($0) / 8)).rounded()) }
        #expect(Automix.seed(beats: logits(wobble), downbeats: logits([])) == nil)
    }

    @Test func seedsNoGridWhereTheTempoRamps() throws {
        // Gaps from 0.66 s to 0.74 over 12 s, near the grid on average but its ends far off it
        let ramp = (0..<17).map { (n: Int) -> Int in
            let beat = Double(n)
            return Int((7 + 33 * beat + 2 * beat * (beat + 1) / 17).rounded())
        }
        let grid = try #require(Automix.grid(ramp.map { Double($0) / BeatMel.framesPerSecond }, []))
        #expect(grid.drift <= 0.1 && grid.offset > 0.08, "\(grid)")
        let seed = try #require(Automix.seed(beats: logits(ramp), downbeats: logits([])))
        #expect(seed.beats(rate: 1, from: 0, within: 12) == nil)
    }

    @Test func fitsTheSeedsGridToTheMetersSpan() throws {
        // 100 BPM for 10 s then 120 heard from its sixth beat, bars from its fourth, too few gaps steady over the window,
        // so a tail's last 20 s alone, from its first beat with the downbeat in its first bar
        let change = beats(every: 30, from: 7, numbers: 0..<17) + beats(every: 25, from: 510, numbers: 5..<40)
        let bars = beats(every: 25, from: 510, numbers: stride(from: 3, to: 40, by: 4))
        let seed = try #require(Automix.seed(beats: logits(change), downbeats: logits(bars)))
        let tail = try #require(seed.beats(rate: 1, from: -10, within: 20))
        let off = [tail.period - 0.5, tail.first - 0.2, (tail.downbeat ?? 0) - 1.7]
        #expect(whole(seed) == nil && off.allSatisfy { abs($0) < 1e-9 }, "\(tail)")
        // Beats for 8 s, too few to cover 25
        let early = try #require(Automix.seed(beats: logits(beats(every: 25, from: 7, numbers: 0..<16)), downbeats: logits([])))
        #expect(early.beats(rate: 1, from: 0, within: 12) != nil && early.beats(rate: 1, from: 0, within: 25) == nil)
    }

    @Test func numbersASpansBeatsByTheWholeWindowsGap() throws {
        // Off beats before every beat for 13 s then before one in four, so the window's gap is half a beat, and a span
        // from 14 s with them in two of five gaps keeps to it, where alone it would find too few gaps steady
        let offBeats = beats(every: 40, from: 7, numbers: (0..<36).filter { $0 < 16 || $0 % 4 == 0 })
        let heard = (beats(every: 40, from: 27, numbers: 0..<36) + offBeats).sorted()
        let seed = try #require(Automix.seed(beats: logits(heard), downbeats: logits([])))
        let span = try #require(seed.beats(rate: 1, from: -14, within: 12))
        #expect(abs(span.period - 0.8) < 1e-9 && abs(span.first - 0.14) < 1e-9, "\(span)")
    }

    @Test func keepsTheSeedsBeatsTheDownbeatsFallOn() throws {
        // 333 BPM with bars of eight from the fourth beat, so 167 BPM in bars of four from the second kept
        let eighths = beats(every: 9, from: 7, numbers: 0..<160)
        let bar = beats(every: 9, from: 7, numbers: stride(from: 3, to: 160, by: 8))
        let fast = try #require(whole(Automix.seed(beats: logits(eighths), downbeats: logits(bar))))
        let bars = ((fast.downbeat ?? .nan) - 0.68) / 1.44
        #expect(abs(fast.period - 0.36) < 1e-9 && abs(bars - bars.rounded()) < 1e-9, "\(fast)")
        // Off beats heard before two beats in five, the first peak one, so the beats alone every 0.8 s, by the
        // downbeats or else as heard most
        let offBeats = (beats(every: 40, from: 27, numbers: 0..<36) + beats(every: 40, from: 7, numbers: (0..<36).filter { $0 % 5 < 2 })).sorted()
        let downbeats = beats(every: 40, from: 27, numbers: stride(from: 1, to: 36, by: 4))
        let slow = try #require(whole(Automix.seed(beats: logits(offBeats), downbeats: logits(downbeats))))
        #expect(abs(slow.period - 0.8) < 1e-9 && abs(slow.first - 0.54) < 1e-9 && abs((slow.downbeat ?? 0) - 1.34) < 1e-9, "\(slow)")
        let unbarred = try #require(whole(Automix.seed(beats: logits(offBeats), downbeats: logits([]))))
        #expect(abs(unbarred.period - 0.8) < 1e-9 && abs(unbarred.first - 0.54) < 1e-9, "\(unbarred)")
    }

    @Test func keepsTheBeatsEachSpansOwnDownbeatsFallOn() throws {
        // 187.5 BPM in bars of four beats, one of five at 12 s, so most downbeats in the window fall on the other beats
        let bars = Array(stride(from: 0, through: 36, by: 4)) + Array(stride(from: 41, to: 93, by: 4))
        let seed = try #require(
            Automix.seed(beats: logits(beats(every: 16, from: 7, numbers: 0..<93)), downbeats: logits(beats(every: 16, from: 7, numbers: bars)))
        )
        let intro = try #require(seed.beats(rate: 1, from: 0, within: 12))
        #expect(abs(intro.period - 0.64) < 1e-9 && abs(intro.first - 0.14) < 1e-9, "\(intro)")
        let tail = try #require(seed.beats(rate: 1, from: -18, within: 12))
        #expect(abs(tail.period - 0.64) < 1e-9 && abs(tail.first - 0.38) < 1e-9, "\(tail)")
    }

    @Test func dropsAKeptGridNoClockCounts() throws {
        let read = { (json: String) in try JSONDecoder().decode(Automix.Beats.self, from: Data(json.utf8)) }
        for period in ["0", "-1"] {
            #expect(throws: DecodingError.self) { try read(#"{"period":\#(period),"first":0}"#) }
        }
        #expect(try read(#"{"period":1,"first":0,"downbeat":2}"#) == Automix.Beats(period: 1, first: 0, downbeat: 2))
    }

    @Test func movesTheModelsGridBackPastItsFirstFrame() throws {
        let rate = Fixtures.rate
        let period = 60 / 124 * rate
        // Clicks a beat less 5 ms on, a seed 25 ms late, so moved before frame 0 and counted from the next beat, the
        // bar on the same click, the second
        let late = 0.02 * rate
        let seed = Automix.Beats(period: period, first: late, downbeat: late + 2 * period)
        let beats = try #require(analysed(clicks(124, from: period / rate - 0.005, for: 20), seed: seed).beats)
        let click = period - 0.005 * rate
        #expect(seconds(abs(beats.first - click)) < 0.003 && abs((beats.downbeat ?? .nan) - beats.first - period) < 1e-6, "\(beats)")
    }

    @Test func movesTheModelsGridOntoTheAttacks() throws {
        let rate = Fixtures.rate
        let (period, first) = (60 / 124 * rate, 0.13 * rate)
        let samples = clicks(124, from: 0.13, for: 20)
        let clicksMeter = metered(samples)
        // 25 ms late, its bar from the third beat, so it lands where the onsets' own grid does with its bar kept
        let late = Automix.Beats(period: period, first: first + 0.025 * rate, downbeat: first + 0.025 * rate + 2 * period)
        let beats = try #require(clicksMeter.analysis(seed: late).beats)
        let own = try #require(clicksMeter.analysis().beats)
        #expect(abs(beats.first - own.first) < 0.001 * rate && seconds(abs(beats.first - first)) < 0.003, "\(beats) against \(own)")
        #expect(beats.period == period && abs((beats.downbeat ?? .nan) - beats.first - 2 * period) < 1e-6, "\(beats)")
        // Half a beat off, further than it moves, so kept
        let off = Automix.Beats(period: period, first: first + period / 2, downbeat: nil)
        #expect(clicksMeter.analysis(seed: off).beats == off)
        // Over onsets tied to no beat, kept too
        var rng = Fixtures.WhiteNoise(seed: 7)
        var scattered = [Float](repeating: 0, count: samples.count)
        var at = 0.0
        while Int(at) + 240 < scattered.count / 2 {
            for frame in Int(at)..<Int(at) + 240 { (scattered[2 * frame], scattered[2 * frame + 1]) = (0.8, 0.8) }
            at += (0.125 + 0.15 * Double(rng.next())) * rate
        }
        let seed = Automix.Beats(period: period, first: first, downbeat: first)
        #expect(analysed(scattered, seed: seed).beats == seed)
        // Its bars agreed on none, so none from the bass either
        let barless = Automix.Beats(period: period, first: first, downbeat: nil)
        let accentedMeter = metered(accented(124, 20, 1))
        let kept = try #require(accentedMeter.analysis(seed: barless).beats)
        #expect(accentedMeter.analysis().beats?.downbeat != nil && kept.period == period && kept.downbeat == nil, "\(kept)")
    }

    @Test func mergesThreeFrameFlatLogitPlateausIntoOnePeak() {
        var flat = [Float](repeating: -5, count: 30)
        flat.replaceSubrange(10...12, with: [2, 2, 2])
        let found = Automix.peaks(flat)
        #expect(found.count == 1 && abs(found[0] - 11) < 1e-9, "\(found)")
    }

    @Test func keepsDownbeatsWhenHalvingFastTempos() throws {
        // 184 BPM in bars of four halves to 92 BPM, keeping its bar phase on the halved beats
        let step = 60 / 184.0 * BeatMel.framesPerSecond
        let beatFrames = (0..<90).map { Int((7 + Double($0) * step).rounded()) }.filter { $0 < BeatMel.windowFrames }
        let downbeats = stride(from: 0, to: beatFrames.count, by: 4).map { beatFrames[$0] }
        let grid = try #require(whole(Automix.seed(beats: logits(beatFrames), downbeats: logits(downbeats))))
        #expect(abs(60 / grid.period - 92) < 0.2, "\(grid)")
        let downbeat = try #require(grid.downbeat, "\(grid)")
        #expect(abs(downbeat - grid.first) < 1e-6, "\(grid)")
    }

    @Test func ignoresDownbeatsOutsideTheMetersSpan() throws {
        // Conflicting downbeats in an earlier 100 BPM section never spoil a later 120 BPM span's bar phase
        let change = beats(every: 30, from: 7, numbers: 0..<24) + beats(every: 25, from: 750, numbers: 0..<30)
        let outside = beats(every: 30, from: 7, numbers: stride(from: 0, to: 24, by: 3))
        let inside = beats(every: 25, from: 750, numbers: stride(from: 1, to: 30, by: 4))
        let seed = try #require(Automix.seed(beats: logits(change), downbeats: logits((outside + inside).sorted())))
        let tail = try #require(seed.beats(rate: 1, from: -15, within: 15))
        #expect(abs(tail.period - 0.5) < 1e-9 && abs((tail.downbeat ?? .nan) - 0.5) < 1e-9, "\(tail)")
    }

    @Test func acceptsFourUnanimousDownbeats() throws {
        // A slow 75 BPM span with four clean downbeats and zero dissenters gets a bar, one dissenter still rejects it
        let slow = beats(every: 40, from: 7, numbers: 0..<20)
        let clean = beats(every: 40, from: 7, numbers: [1, 5, 9, 13])
        let barred = try #require(Automix.seed(beats: logits(slow), downbeats: logits(clean))?.beats(rate: 1, from: 0, within: 16))
        #expect(abs(barred.period - 0.8) < 1e-9 && abs((barred.downbeat ?? .nan) - 0.94) < 1e-9, "\(barred)")
        let split = beats(every: 40, from: 7, numbers: [1, 3, 5, 9, 13])
        let unbarred = try #require(Automix.seed(beats: logits(slow), downbeats: logits(split))?.beats(rate: 1, from: 0, within: 16))
        #expect(unbarred.downbeat == nil, "\(unbarred)")
    }
}
