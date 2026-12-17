import Accelerate
import CoreML

/// A model and FFT belong to the singing reader's serial queue. Large input tensors live for one scan.
final class VocalModel {
    private let kind: VocalSpectrum.Kind
    private let url: URL?
    private var model: MLModel?
    private var policy = ModelLoadPolicy()
    private var spectrum: VocalSpectrum?

    init(_ kind: VocalSpectrum.Kind, url: URL?) {
        self.kind = kind
        self.url = url
    }

    var loaded: Bool { model != nil }

    func evict() {
        model = nil
        spectrum = nil
    }

    private func load() throws -> MLModel {
        if let model { return model }
        guard let url else { throw VocalError.unavailable }
        model = policy.attempt(kind == .events ? "LilyEvents" : "LilyVocals") {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuOnly
            let loaded = try MLModel(contentsOf: url, configuration: config)
            guard let input = loaded.modelDescription.inputDescriptionsByName["spectrum"]?.multiArrayConstraint,
                  input.dataType == .float32, input.shape.map(\.intValue) == kind.shape,
                  let output = loaded.modelDescription.outputDescriptionsByName["scores"]?.multiArrayConstraint,
                  output.dataType == .float32, output.shape.map(\.intValue) == [kind.outputCount] else {
                throw VocalError.unavailable
            }
            return loaded
        }
        guard let model else { throw VocalError.unavailable }
        return model
    }

    func scores(_ audio: VocalAudio) throws -> [Float] {
        try Task.checkCancellation()
        guard MusicReading.rates.contains(audio.rate), !audio.mono.isEmpty,
              audio.side == nil || audio.side?.count == audio.mono.count,
              Double(audio.mono.count) <= MusicCues.maxSeconds * audio.rate else { throw VocalError.invalidAudio }
        let model = try load()
        if spectrum == nil { spectrum = VocalSpectrum(kind) }
        guard let spectrum else { throw VocalError.unavailable }
        try Task.checkCancellation()
        let input = try MLMultiArray(shape: kind.shape.map(NSNumber.init(value:)), dataType: .float32)
        let provider = try MLDictionaryFeatureProvider(dictionary: ["spectrum": input])
        switch kind {
        case .events:
            var scratch = [Float]()
            let samples = try samples(audio, channel: nil, into: &scratch)
            var result = [Float]()
            let hop = kind.length / kind.outputCount
            let frames = (samples.count + hop - 1) / hop
            result.reserveCapacity(frames)
            for first in stride(from: 0, to: frames, by: kind.outputCount) {
                // Give a short final block some real music on its left instead of mostly padding.
                let start = max(0, min(first, frames - kind.outputCount))
                try spectrum.fill(samples, start: start * hop, channel: 0, into: input)
                let predictions = try predict(model, provider)
                result.append(contentsOf: predictions[(first - start)..<min(frames - start, kind.outputCount)])
            }
            return result
        case .vocals:
            // The last 30 seconds cover the handover even when silence trimming extends the scan.
            var scratch = [Float]()
            for channel in 0..<(audio.side == nil ? 1 : 2) {
                try autoreleasepool {
                    let samples = try samples(audio, channel: channel, tailLimit: kind.length, into: &scratch)
                    try spectrum.fill(
                        samples, start: max(0, samples.count - kind.length), channel: channel, into: input, mono: audio.side == nil
                    )
                }
            }
            // Drop the 5.3 MB channel buffer before Core ML runs.
            scratch = []
            return try predict(model, provider)
        }
    }

    private func predict(_ model: MLModel, _ input: MLDictionaryFeatureProvider) throws -> [Float] {
        try Task.checkCancellation()
        guard MusicReading.allowsPrediction else { throw VocalError.unavailable }
        return try autoreleasepool {
            let result = try model.prediction(from: input)
            try Task.checkCancellation()
            guard let output = result.featureValue(for: "scores")?.multiArrayValue,
                  output.dataType == .float32, output.shape.map(\.intValue) == [kind.outputCount] else {
                throw VocalError.unavailable
            }
            let stride = output.strides[0].intValue
            return try output.withUnsafeBufferPointer(ofType: Float.self) { values in
                guard stride > 0, stride <= (values.count - 1) / (kind.outputCount - 1) else { throw VocalError.unavailable }
                var scores = [Float]()
                scores.reserveCapacity(kind.outputCount)
                for i in 0..<kind.outputCount {
                    let score = values[i * stride]
                    guard score.isFinite, score >= 0, score <= 1.001 else { throw VocalError.unavailable }
                    scores.append(min(score, 1))
                }
                return scores
            }
        }
    }

    private static func combine(
        mono: UnsafePointer<Float>, side: UnsafePointer<Float>, count: Int, channel: Int, into out: UnsafeMutablePointer<Float>
    ) {
        let n = vDSP_Length(count)
        if channel == 0 {
            vDSP_vadd(mono, 1, side, 1, out, 1, n)
        } else {
            // vDSP_vsub(B, A, C) computes C = A - B (mono - side).
            vDSP_vsub(side, 1, mono, 1, out, 1, n)
        }
    }

    /// Rebuilds one stereo channel at a time, reusing `buffer` so we don't keep faulting a fresh 5 MB block.
    private func samples(_ audio: VocalAudio, channel: Int?, tailLimit: Int? = nil, into buffer: inout [Float]) throws -> [Float] {
        try Task.checkCancellation()
        let target = Double(kind.rate)
        let side = channel == nil ? nil : audio.side
        if audio.rate == target && side == nil { return audio.mono }
        if audio.rate == target, let side, let channel {
            let start = tailLimit.map { max(0, audio.mono.count - $0) } ?? 0
            let count = audio.mono.count - start
            func fill(_ out: UnsafeMutablePointer<Float>) throws {
                try audio.mono.withUnsafeBufferPointer { mix in
                    try side.withUnsafeBufferPointer { difference in
                        guard let base = mix.baseAddress, let delta = difference.baseAddress else { throw VocalError.invalidAudio }
                        Self.combine(mono: base + start, side: delta + start, count: count, channel: channel, into: out)
                    }
                }
            }
            if buffer.count == count {
                try buffer.withUnsafeMutableBufferPointer { dst in
                    guard let out = dst.baseAddress else { throw VocalError.invalidAudio }
                    try fill(out)
                }
            } else {
                buffer = try [Float](unsafeUninitializedCapacity: count) { dst, initialized in
                    guard let out = dst.baseAddress else { throw VocalError.invalidAudio }
                    try fill(out)
                    initialized = count
                }
            }
            return buffer
        }
        // Keep 256 samples of resampler warm-up before the tail window so filter transients settle cleanly.
        let sourceStart = tailLimit.map {
            max(0, audio.mono.count - Int((Double($0) * audio.rate / target).rounded(.up)) - 256)
        } ?? 0
        let sourceCount = audio.mono.count - sourceStart
        let expected = Int((Double(sourceCount) * target / audio.rate).rounded())
        guard let resampler = Resampler(from: audio.rate, to: target) else { throw VocalError.unavailable }
        var out = buffer
        buffer = []
        defer { buffer = out }
        out.removeAll(keepingCapacity: true)
        out.reserveCapacity(expected)
        func append(_ run: UnsafePointer<Float>, _ count: Int) {
            let taken = min(count, expected - out.count)
            if taken > 0 { out.append(contentsOf: UnsafeBufferPointer(start: run, count: taken)) }
        }
        let chunk = 8_192
        try audio.mono.withUnsafeBufferPointer { mix in
            guard let base = mix.baseAddress else { throw VocalError.invalidAudio }
            if let side, let channel {
                try side.withUnsafeBufferPointer { difference in
                    guard let delta = difference.baseAddress else { throw VocalError.invalidAudio }
                    try withUnsafeTemporaryAllocation(of: Float.self, capacity: min(chunk, sourceCount)) { temp in
                        guard let scratch = temp.baseAddress else { throw VocalError.invalidAudio }
                        for offset in stride(from: 0, to: sourceCount, by: chunk) {
                            try Task.checkCancellation()
                            let count = min(chunk, sourceCount - offset)
                            let start = sourceStart + offset
                            Self.combine(mono: base + start, side: delta + start, count: count, channel: channel, into: scratch)
                            resampler.add(scratch, count: count, append)
                        }
                    }
                }
            } else {
                for offset in stride(from: 0, to: sourceCount, by: chunk) {
                    try Task.checkCancellation()
                    let count = min(chunk, sourceCount - offset)
                    resampler.add(base + sourceStart + offset, count: count, append)
                }
            }
        }
        resampler.finish(append)
        guard !out.isEmpty, out.count >= expected - 1 else { throw VocalError.unavailable }
        return out
    }
}

enum VocalError: Error {
    case invalidAudio, unavailable
}
