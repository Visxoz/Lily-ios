import CoreML
import Testing
@testable import YTMAudio

struct VocalSpectrumTests {
    @Test func eventPowerMatchesDirectFourierSumsAtBothEdges() throws {
        let spectrum = try #require(VocalSpectrum(.events))
        let input = try MLMultiArray(shape: [1, 1, 128, 1_000], dataType: .float32)
        var samples = [Float](repeating: 0, count: 160_002)
        samples[0] = 4
        samples[1] = 1
        samples[2] = 0.5
        samples[101] = -0.25
        samples[80_051] = 1
        samples[159_996] = 0.75
        samples[160_000] = -1
        samples[160_001] = 4
        try spectrum.fill(samples, start: 1, channel: 0, into: input)
        let reference: [(Int, [Float])] = [
            (0, [-2.323619, 0.961655, 1.012625, 0.972691, 1.076393, 0.847619, 0.945539]),
            (1, [-2.323619, 0.033214, 0.080679, 0.048024, 0.363647, 0.558204, 0.814324]),
            (500, [-2.323619, -0.553637, -0.259249, 0.167430, 0.698139, 1.145645, 1.395617]),
            (999, [-2.323619, -0.124815, -0.065416, -0.010206, 0.257149, 0.082848, 0.329543]),
        ]
        for (frame, values) in reference {
            for (band, expected) in zip([0, 1, 10, 31, 64, 99, 127], values) {
                let actual = input[band * 1_000 + frame].floatValue
                #expect(abs(actual - expected) < 1e-4, "frame \(frame), band \(band)")
            }
        }

        // A single sample leaves one nonzero difference against the padded silence
        try spectrum.fill([1], start: 0, channel: 0, into: input)
        #expect(abs(input[127_000].floatValue - 1.186010) < 1e-4)
        #expect(abs(input[127_999].floatValue + 2.323619) < 1e-4)
    }

    @Test func vocalMagnitudesKeepChannelsSeparateAndReflectBeforeWindowing() throws {
        let spectrum = try #require(VocalSpectrum(.vocals))
        let input = try MLMultiArray(shape: [1_292, 2_974], dataType: .float32)
        try spectrum.fill([Float](repeating: 1, count: 1_323_000), start: 0, channel: 0, into: input)
        try spectrum.fill([4, 0, 1], start: 1, channel: 1, into: input)
        for frame in [0, 600, 1_291] {
            let start = frame * 2_974
            #expect(abs(input[start].floatValue - 2_048) < 1e-3)
            #expect(abs(input[start + 1].floatValue - 1_024) < 1e-3)
            #expect(input[start + 1_486].floatValue < 1e-3)
        }
        // The reflected impulse pair gives a cosine across the first frame
        #expect(abs(input[1_487].floatValue - 1.999999) < 1e-5)
        #expect(abs(input[2_973].floatValue - 1.301693) < 1e-5)
        #expect(input[input.count - 1].floatValue == 0)

        try spectrum.fill([1, 0.25], start: 0, channel: 0, into: input, mono: true)
        for bin in [0, 1, 1_486] {
            #expect(input[bin].floatValue == input[1_487 + bin].floatValue)
            #expect(input[600 * 2_974 + bin].floatValue == 0)
            #expect(input[600 * 2_974 + 1_487 + bin].floatValue == 0)
        }
    }

    @Test func rejectsInvalidOffsetsAndTensorLayouts() throws {
        let spectrum = try #require(VocalSpectrum(.events))
        let input = try MLMultiArray(shape: [1, 1, 128, 1_000], dataType: .float32)
        let transposed = try MLMultiArray(shape: [1, 1, 1_000, 128], dataType: .float32)
        let wrongType = try MLMultiArray(shape: input.shape, dataType: .float16)
        #expect(throws: (any Error).self) { try spectrum.fill([], start: -1, channel: 0, into: input) }
        #expect(throws: (any Error).self) { try spectrum.fill([], start: .max, channel: 0, into: input) }
        #expect(throws: (any Error).self) { try spectrum.fill([], start: 0, channel: 1, into: input) }
        #expect(throws: (any Error).self) { try spectrum.fill([], start: 0, channel: 0, into: transposed) }
        #expect(throws: (any Error).self) { try spectrum.fill([], start: 0, channel: 0, into: wrongType) }
    }
}
