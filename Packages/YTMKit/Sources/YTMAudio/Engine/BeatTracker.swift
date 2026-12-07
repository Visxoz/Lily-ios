import CoreML
import os

/// Finds the beat in a window's mel, so the engine's tests stand in for the model
protocol BeatTracking: AnyObject, Sendable {
    /// The window's beats and downbeats, nil should they be too few or drift, throws should the model not run
    func seed(_ mel: [Float]) async throws -> Automix.Seed?
}

/// Beat This! compiled for Core ML, on a queue of its own as a prediction blocks and MLModel isn't Sendable
actor BeatTracker: BeatTracking {
    private struct Unavailable: Error {}

    private nonisolated let queue = DispatchSerialQueue(label: "Lily.beats", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let url: URL
    /// Loaded at first use, nil should it not load
    private lazy var model: MLModel? = load()

    init(url: URL) {
        self.url = url
    }

    /// Loads ahead of the first window as compiling for the Neural Engine can take 20 s, false should it not load
    func prepare() -> Bool {
        model != nil
    }

    func seed(_ mel: [Float]) throws -> Automix.Seed? {
        // A window of an item gone is never predicted
        try Task.checkCancellation()
        guard let model, mel.count == BeatMel.windowFrames * BeatMel.bands else { throw Unavailable() }
        let started = Date.now
        let (frames, bands) = (BeatMel.windowFrames, BeatMel.bands)
        let input = try MLMultiArray(shape: [1, frames, bands].map { NSNumber(value: $0) }, dataType: .float32)
        input.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, strides in
            // In one go when its rows are unpadded
            if strides[1] == bands, strides[2] == 1, buffer.count >= mel.count {
                _ = buffer.update(fromContentsOf: mel)
            } else {
                for frame in 0..<frames {
                    for band in 0..<bands {
                        buffer[frame * strides[1] + band * strides[2]] = mel[frame * bands + band]
                    }
                }
            }
        }
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["spect": input]))
        guard let logits = output.featureValue(for: "logits")?.multiArrayValue, logits.dataType == .float32,
              logits.shape.map(\.intValue) == [1, 2, frames] else { throw Unavailable() }
        // By strides, as the Neural Engine pads the rows
        let strides = logits.strides.map(\.intValue)
        let rows = logits.withUnsafeBufferPointer(ofType: Float.self) { buffer in
            (0..<2).map { row in (0..<frames).map { buffer[row * strides[1] + $0 * strides[2]] } }
        }
        Logger.audio.debug("Beat model: a window in \(Date.now.timeIntervalSince(started) * 1_000, format: .fixed(precision: 0)) ms")
        return Automix.seed(beats: rows[0], downbeats: rows[1])
    }

    private func load() -> MLModel? {
        let configuration = MLModelConfiguration()
        // The GPU gives wrong logits, and isn't there in the background
        configuration.computeUnits = .cpuAndNeuralEngine
        let started = Date.now
        do {
            let model = try MLModel(contentsOf: url, configuration: configuration)
            Logger.audio.debug("Beat model: loaded in \(Date.now.timeIntervalSince(started), format: .fixed(precision: 1)) s")
            return model
        } catch {
            Logger.audio.error("Beat model: won't load, \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }
}
