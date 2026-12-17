import Foundation
import Testing
@testable import YTMAudio

/// `samples` in mono through a mel at `rate`, 1,001 frames at a time as decoders hand them unevenly
private func mel(_ samples: [Float], rate: Double) throws -> BeatMel {
    let mel = try #require(BeatMel(rate: rate, seconds: Double(samples.count) / rate))
    Fixtures.feed(samples) { mel.add(mono: $0, count: $1) }
    mel.finish()
    return mel
}

struct BeatMelTests {
    @Test func matchesTorchaudio() throws {
        var x = (0..<44_100).map { n in
            0.5 * sin(2 * Double.pi * 440 * Double(n) / 22_050) + 0.3 * sin(2 * Double.pi * 3_000 * Double(n) / 22_050 + 0.5)
        }
        for k in 0..<4 { x[k * 11_025] += 0.8 }
        let found = try mel(x.map { Float($0) }, rate: 22_050)
        try #require(found.frames == 101)
        // torchaudio's values, from build/models/scripts/melref.py
        let want: [(frame: Int, values: [Float])] = [
            (0, [5.84059, 6.45973, 1.69928, 4.75994, 4.37785, 5.58529]),
            (1, [2.81598, 3.38614, 0.51029, 1.85877, 1.54367, 2.59516]),
            (50, [3.39872, 3.42979, 3.48117, 4.13493, 5.08399, 5.79484]),
            (100, [5.75, 6.40844, 3.54581, 4.11611, 4.46946, 4.19559]),
        ]
        for (frame, values) in want {
            for (band, value) in zip([0, 10, 40, 64, 100, 127], values) {
                let at = found.mel[frame * BeatMel.bands + band]
                #expect(abs(at - value) < 1e-3, "frame \(frame), band \(band): \(at)")
            }
        }
        let sum = found.mel.reduce(0.0) { $0 + Double($1) }
        #expect(abs(sum - 13_635.39453125) < 13.6, "sum \(sum)")
    }

    @Test func padsAWindowFromBeforeItsFirstFrame() throws {
        let found = try mel((0..<22_050).map { Float(sin(2 * Double.pi * 440 * Double($0) / 22_050)) }, rate: 22_050)
        try #require(found.frames > 0)
        let input = found.window(from: -3)
        let (lead, end) = (3 * BeatMel.bands, 3 * BeatMel.bands + found.mel.count)
        try #require(input.count == BeatMel.windowFrames * BeatMel.bands)
        #expect(input[..<lead].allSatisfy { $0 == 0 } && input[lead..<end].elementsEqual(found.mel) && input[end...].allSatisfy { $0 == 0 })
    }

    @Test func resamplesWithNoDelay() throws {
        let clicks = [0.1, 0.35, 0.6, 0.85]
        for rate in [44_100.0, 48_000] {
            let resampler = try #require(Resampler(from: rate, to: 22_050))
            var input = [Float](repeating: 0, count: Int(rate))
            for t in clicks { input[Int((t * rate).rounded())] = 1 }
            var output: [Float] = []
            let keep = { (run: UnsafePointer<Float>, count: Int) in output += UnsafeBufferPointer(start: run, count: count) }
            input.withUnsafeMutableBufferPointer { input in
                guard let base = input.baseAddress else { return }
                for start in stride(from: 0, to: input.count, by: 1_001) {
                    resampler.add(base + start, count: min(1_001, input.count - start), keep)
                }
            }
            resampler.finish(keep)
            try #require(output.count > 22_050 * 9 / 10, "\(rate) Hz: \(output.count) out")
            for t in clicks {
                let at = Int((t * 22_050).rounded())
                let peak = (at - 20...at + 20).max { abs(output[$0]) < abs(output[$1]) } ?? 0
                #expect(abs(peak - at) <= 1, "\(rate) Hz: a click at \(t) s peaks at \(peak), not \(at)")
            }
        }
    }

    @Test func putsAClickInItsFrameAfterResampling() throws {
        let rate = 44_100.0
        var samples = [Float](repeating: 0, count: Int(2 * rate))
        for t in [0.5, 1.02] { samples[Int(t * rate)] = 1 }
        let found = try mel(samples, rate: rate)
        let loudness = (0..<found.frames).map { frame in found.mel[frame * BeatMel.bands..<(frame + 1) * BeatMel.bands].reduce(0, +) }
        let loudest = loudness.indices.sorted { loudness[$0] > loudness[$1] }.prefix(2).sorted()
        #expect(loudest == [25, 51], "\(loudest)")
    }

    @Test func resamplesLargeChunksFromLowRatesWithoutDroppingFrames() throws {
        // 8,192-frame decoder chunks at 16 kHz expand past the resampler's 4,096-frame output buffer
        let rate = 16_000.0
        let resampler = try #require(Resampler(from: rate, to: 22_050))
        var input = [Float](repeating: 0, count: 16_384)
        input[12_000] = 1
        var output: [Float] = []
        let keep = { (run: UnsafePointer<Float>, count: Int) in output += UnsafeBufferPointer(start: run, count: count) }
        input.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for start in stride(from: 0, to: buffer.count, by: 8_192) {
                resampler.add(base + start, count: min(8_192, buffer.count - start), keep)
            }
        }
        resampler.finish(keep)
        let expected = Int((Double(input.count) * 22_050 / rate).rounded())
        #expect(abs(output.count - expected) <= 64, "got \(output.count) frames, expected \(expected)")
        let at = Int((12_000 * 22_050 / rate).rounded())
        let peak = (at - 20...at + 20).max { abs(output[$0]) < abs(output[$1]) } ?? 0
        #expect(abs(peak - at) <= 2, "click peaked at \(peak), not \(at)")
    }

    @Test func takeWindowMatchesWindowAcrossFullShortAndShiftedInputs() throws {
        // Tile one short sine cycle into a 1 s buffer so we don't compute 700,000 sines in the test.
        let cycle = (0..<100).map { Float(sin(2 * Double.pi * Double($0) / 100)) }
        let oneSecond = (0..<22_050).map { cycle[$0 % 100] }

        // A clip over 30 s trims or shifts frames in place for `first >= 0` and clears `mel`.
        for first in [0, 3] {
            let longMel = try #require(BeatMel(rate: 22_050, seconds: 31))
            for _ in 0..<30 { Fixtures.feed(oneSecond) { longMel.add(mono: $0, count: $1) } }
            Fixtures.feed(Array(oneSecond.prefix(2_205))) { longMel.add(mono: $0, count: $1) }
            let want = longMel.window(from: first)
            #expect(longMel.frames > BeatMel.windowFrames)
            #expect(longMel.takeWindow(from: first) == want && longMel.mel.isEmpty)
        }

        // A clip under 30 s pads the tail with silence and clears `mel`, and negative `first` matches `window(from:)`.
        let refShort = try mel(oneSecond, rate: 22_050)
        for first in [0, -3] {
            let want = refShort.window(from: first)
            let consumed = try #require(BeatMel(rate: 22_050, seconds: 30))
            Fixtures.feed(oneSecond) { consumed.add(mono: $0, count: $1) }
            #expect(consumed.takeWindow(from: first) == want && consumed.mel.isEmpty)
        }
    }
}
