import Foundation
import Testing
@testable import YTMAudio

/// Logits of -5 with a peak of 4 at each frame given, 1 either side, as the model's are around a beat.
private func logits(_ peaks: [Int], count: Int = BeatMel.windowFrames) -> [Float] {
    var logits = [Float](repeating: -5, count: count)
    for peak in peaks {
        logits[peak] = 4
        for side in [peak - 1, peak + 1] where logits.indices.contains(side) {
            logits[side] = max(logits[side], 1)
        }
    }
    return logits
}

/// Frames of beats `every` frames from `from`, numbered from 0, leaving out `missing`.
private func beats(every: Int, from: Int, numbers: some Sequence<Int>, missing: Set<Int> = []) -> [Int] {
    numbers.filter { !missing.contains($0) }.map { from + $0 * every }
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
    }

    @Test func seedsAGridFromSteadyBeatsAndBars() throws {
        // 120 BPM from 0.14 s, a beat missed, a stray peak 0.6 of a beat on, bars from the third beat with one stray downbeat
        let beatFrames = (beats(every: 25, from: 7, numbers: 0..<60, missing: [11]) + [772]).sorted()
        let downbeats = beats(every: 25, from: 7, numbers: Array(stride(from: 2, to: 60, by: 4)) + [5])
        let seed = try #require(Automix.seed(beats: logits(beatFrames), downbeats: logits(downbeats)))
        #expect(abs(seed.period - 0.5) < 1e-9 && abs(seed.beat - 0.14) < 1e-9, "\(seed)")
        #expect(abs((seed.downbeat ?? 0) - 1.14) < 1e-9, "\(seed)")
        // Given to a meter only where it heard six beats, from 0.14 s every 0.5 s
        #expect(seed.beats(rate: 1, from: 0, within: 3) != nil && seed.beats(rate: 1, from: 0, within: 2) == nil)
        // A downbeat heard before the first beat numbers back from it
        let late = beats(every: 25, from: 7, numbers: 1..<60)
        let early = beats(every: 25, from: 7, numbers: [0] + Array(stride(from: 3, to: 60, by: 4)))
        let numbered = try #require(Automix.seed(beats: logits(late), downbeats: logits(early)))
        #expect(abs((numbered.downbeat ?? 0) - 1.64) < 1e-9, "\(numbered)")
    }

    @Test func seedsAGridThroughStretchesOfMissedBeats() throws {
        // A third of the gaps two beats long, as the model hears only every other beat for a while, bars from the
        // fourth beat, their downbeats there on beats it missed
        let missing = Set(stride(from: 11, through: 39, by: 2))
        let beatFrames = beats(every: 25, from: 7, numbers: 0..<60, missing: missing)
        let downbeats = beats(every: 25, from: 7, numbers: stride(from: 3, to: 60, by: 4))
        let seed = try #require(Automix.seed(beats: logits(beatFrames), downbeats: logits(downbeats)))
        #expect(abs(seed.period - 0.5) < 1e-9 && abs(seed.beat - 0.14) < 1e-9, "\(seed)")
        #expect(abs((seed.downbeat ?? 0) - 1.64) < 1e-9, "\(seed)")
        // Two stray peaks a beat apart about a missed beat, kept by neither neighbour
        let strays = (beats(every: 25, from: 7, numbers: 0..<60, missing: Set(stride(from: 5, through: 25, by: 2))) + [270, 294]).sorted()
        let past = try #require(Automix.seed(beats: logits(strays), downbeats: logits([])))
        #expect(abs(past.period - 0.5) < 1e-9 && abs(past.beat - 0.14) < 1e-9 && !past.times.contains(5.4), "\(past)")
        // Most gaps two beats long, so the grid at half the tempo, the lone beats after dropped
        let sparse = beats(every: 25, from: 7, numbers: 0..<60, missing: Set(stride(from: 1, through: 51, by: 2)))
        let half = try #require(Automix.seed(beats: logits(sparse), downbeats: logits([])))
        #expect(abs(half.period - 1) < 1e-9 && abs(half.beat - 0.14) < 1e-9 && half.times.count == 27, "\(half)")
    }

    @Test func seedsAGridThroughJitterAndAnOffBeatFirstPeak() throws {
        // Each beat up to a frame early or late, the first 3 frames early and one mid-window 5 late, both dropped
        let jitter = [0, 1, 0, -1]
        let beatFrames = [4] + (1..<60).map { 7 + 25 * $0 + ($0 == 30 ? 5 : jitter[$0 % jitter.count]) }
        let seed = try #require(Automix.seed(beats: logits(beatFrames), downbeats: logits([])))
        let beats = (seed.beat - 0.14) / 0.5
        #expect(abs(seed.period - 0.5) < 0.002 && abs(beats - beats.rounded()) < 0.02 && seed.times.count == 58, "\(seed)")
    }

    @Test func seedsNothingFromTooFewOrUnsteadyBeats() throws {
        #expect(Automix.seed(beats: logits(beats(every: 25, from: 7, numbers: 0..<5)), downbeats: logits([])) == nil, "five beats")
        // Swung, 2 to 1 either way round, or a long gap off two beats
        for (first, second) in [(20, 31), (16, 8), (8, 16), (25, 56)] {
            let swung = (0..<30).map { 7 + (first + second) * ($0 / 2) + ($0 % 2) * first }
            #expect(Automix.seed(beats: logits(swung), downbeats: logits([])) == nil, "gaps of \(first) and \(second) frames")
        }
        // More gaps two beats long than one, so too few keep to either
        let sparse = beats(every: 25, from: 7, numbers: 0..<60, missing: Set(stride(from: 1, to: 45, by: 2)))
        #expect(Automix.seed(beats: logits(sparse), downbeats: logits([])) == nil, "most gaps two beats long")
        // Downbeats on every beat of the bar in turn make no bar
        let steady = beats(every: 25, from: 7, numbers: 0..<60)
        let seed = try #require(Automix.seed(beats: logits(steady), downbeats: logits(Array(steady.prefix(8)))))
        #expect(seed.downbeat == nil)
        // Nor do too few agreeing, five of nine, or six against the next beat's four
        for numbers in [[2, 6, 7], [2, 6, 10, 11, 13], [2, 6, 10, 14, 18, 3, 7, 4, 5], [2, 6, 10, 14, 18, 22, 3, 7, 11, 15]] {
            let few = try #require(Automix.seed(beats: logits(steady), downbeats: logits(beats(every: 25, from: 7, numbers: numbers))))
            #expect(few.downbeat == nil, "\(numbers)")
        }
    }

    @Test func refitsTheModelsGridThroughTheOnsets() throws {
        let rate = Fixtures.rate
        let (period, first) = (60 / 124 * rate, 0.13 * rate)
        let samples = clicks(124, from: 0.13, for: 20)
        // A beat mid-window 4 ms late at a period 0.05% long, the bar from the third beat
        let near = Automix.Beats(period: period * 1.0005, first: first + 20 * period + 192, downbeat: first + 22 * period)
        let beats = try #require(analysed(samples, seed: near).beats)
        #expect(abs(tempo(beats) - 124) < 0.25 && offGrid(seconds(beats.first), 0.13, 60 / 124.0) < 0.003, "\(beats)")
        #expect(abs(seconds((beats.downbeat ?? 0) - (first + 2 * period))) < 0.003, "the model's bar: \(beats)")
        // Off the beat, 5% slow, or over silence the onsets can't fit, the model's own grid stands with its bar
        let silence = [Float](repeating: 0, count: samples.count)
        for (far, audio) in [
            (Automix.Beats(period: period, first: first + period / 2, downbeat: first + period / 2), samples),
            (Automix.Beats(period: period * 1.05, first: first, downbeat: first), samples),
            (Automix.Beats(period: period, first: first, downbeat: first + 2 * period), silence),
        ] {
            let own = try #require(analysed(audio, seed: far).beats)
            let (beatsOff, barsOff) = ((own.first - far.first) / far.period, ((own.downbeat ?? .nan) - (far.downbeat ?? 0)) / (4 * far.period))
            #expect(abs(own.period / far.period - 1) < 1e-9 && abs(beatsOff - beatsOff.rounded()) < 1e-6, "\(own)")
            #expect(abs(barsOff - barsOff.rounded()) < 1e-6, "the model's bar: \(own)")
        }
        // Two clicks 1% apart near mid fit within the gates, too few to keep to, so the model's grid stands
        let pair = clicks(124 / 1.01, from: 9.7, for: 10.5) + [Float](repeating: 0, count: Int(9.5 * rate) * 2)
        let model = Automix.Beats(period: period, first: 9.7 * rate, downbeat: 9.7 * rate)
        let kept = try #require(analysed(pair, seed: model).beats)
        #expect(abs(kept.period / period - 1) < 1e-9, "\(kept)")
    }

    @Test func countsTheModelsBarOnItsOwnBeats() throws {
        let rate = Fixtures.rate
        let (period, first) = (60 / 180 * rate, 0.13 * rate)
        // A period 1% long, the bar 60 of its beats before mid-window as a tail's can be, so on beat 2
        let mid = first + 30 * period
        let seed = Automix.Beats(period: period * 1.01, first: mid, downbeat: mid - 60 * period * 1.01)
        let beats = try #require(analysed(clicks(180, from: 0.13, for: 20), seed: seed).beats)
        #expect(abs(seconds((beats.downbeat ?? 0) - (first + 2 * period))) < 0.003, "\(beats)")
    }
}
