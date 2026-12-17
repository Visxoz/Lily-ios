import CoreML

/// Finds the beat in a window's mel, so the engine's tests stand in for the model
protocol BeatTracking: AnyObject, AutomixModel {
    func prepare() async
    var isPrepared: Bool { get async }
    /// The window's beats and downbeats, nil should they be too few or drift, throws should the model not run
    func seed(_ mel: [Float], cpuOnly: @Sendable () -> Bool) async throws -> Automix.Seed?
}

extension BeatTracking {
    func prepare() async {}
    var isPrepared: Bool { true }
}

/// Beat This! compiled for Core ML, on a queue of its own as a prediction blocks and MLModel isn't Sendable
actor BeatTracker: BeatTracking {
    private struct Unavailable: Error {}

    private nonisolated let queue = DispatchSerialQueue(label: "Lily.beats", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let url: URL
    /// Loaded on demand and retried with cooldown should a transient load fail
    private var model: MLModel?
    private var cpuOnly = false
    private var neuralPolicy = ModelLoadPolicy()
    private var cpuPolicy = ModelLoadPolicy()
    /// Reusable input tensor and feature provider so each window avoids a 768 KB ANE allocation
    private var inputArray: MLMultiArray?
    private var inputProvider: MLDictionaryFeatureProvider?
    private lazy var lifetime = ModelLifetime(queue: queue) { [weak self] in
        self?.assumeIsolated { $0.evict() }
    }

    init(url: URL) {
        self.url = url
    }

    private func evict() {
        lifetime.clear()
        model = nil
        inputArray = nil
        inputProvider = nil
    }

    func evict(ifIdleSince moment: ContinuousClock.Instant) {
        if model != nil, lifetime.lastUse <= moment { evict() }
    }

    var isPrepared: Bool { model != nil && !cpuOnly }

    /// Loads ahead of the first window as compiling for the Neural Engine can take 20 s
    func prepare() {
        guard !Task.isCancelled, MusicReading.allowsPrediction, load(cpuOnly: false) != nil else { return }
        lifetime.used()
    }

    func seed(_ mel: [Float], cpuOnly: @Sendable () -> Bool) throws -> Automix.Seed? {
        // The phone may have locked while another window was using the model.
        let locked = cpuOnly()
        do {
            return try predict(mel, cpuOnly: locked, inBackground: cpuOnly)
        } catch where !locked && cpuOnly() {
            return try predict(mel, cpuOnly: true, inBackground: cpuOnly)
        }
    }

    private func predict(_ mel: [Float], cpuOnly: Bool, inBackground: () -> Bool) throws -> Automix.Seed? {
        // A window of an item gone is never predicted
        try Task.checkCancellation()
        guard MusicReading.allowsPrediction, mel.count == BeatMel.windowFrames * BeatMel.bands, MusicReading.valid(mel),
              let model = load(cpuOnly: cpuOnly) else { throw Unavailable() }
        lifetime.used()
        let (frames, bands) = (BeatMel.windowFrames, BeatMel.bands)
        let (input, provider) = try reusableInput(frames: frames, bands: bands)
        // Made by `reusableInput` in C order so contiguous, else the window goes unpredicted rather than misread
        let copied = input.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, strides in
            guard strides.count == 3, strides[1] == bands, strides[2] == 1, buffer.count >= mel.count else { return false }
            _ = buffer.update(fromContentsOf: mel)
            return true
        }
        guard copied, MusicReading.allowsPrediction, cpuOnly || !inBackground() else { throw Unavailable() }
        try Task.checkCancellation()
        return try autoreleasepool {
            let output = try model.prediction(from: provider)
            try Task.checkCancellation()
            guard let logits = output.featureValue(for: "logits")?.multiArrayValue, logits.dataType == .float32,
                  logits.shape.map(\.intValue) == [1, 2, frames] else { throw Unavailable() }
            // By strides, as the Neural Engine pads the rows
            let strides = logits.strides.map(\.intValue)
            let (beats, downbeats) = try logits.withUnsafeBufferPointer(ofType: Float.self) { buffer -> ([Float], [Float]) in
                guard strides.count == 3, strides[1] > 0, strides[1] < buffer.count, strides[2] > 0,
                      strides[2] <= (buffer.count - 1 - strides[1]) / (frames - 1) else { throw Unavailable() }
                func readRow(_ row: Int) throws -> [Float] {
                    let base = row * strides[1]
                    if strides[2] == 1 {
                        let values = Array(buffer[base..<(base + frames)])
                        guard values.allSatisfy(\.isFinite) else { throw Unavailable() }
                        return values
                    }
                    return try (0..<frames).map { frame in
                        let value = buffer[base + frame * strides[2]]
                        guard value.isFinite else { throw Unavailable() }
                        return value
                    }
                }
                return (try readRow(0), try readRow(1))
            }
            return Automix.seed(beats: beats, downbeats: downbeats)
        }
    }

    private func reusableInput(frames: Int, bands: Int) throws -> (MLMultiArray, MLDictionaryFeatureProvider) {
        if let inputArray, let inputProvider { return (inputArray, inputProvider) }
        let input = try MLMultiArray(shape: [1, frames, bands].map { NSNumber(value: $0) }, dataType: .float32)
        let provider = try MLDictionaryFeatureProvider(dictionary: ["spect": input])
        (inputArray, inputProvider) = (input, provider)
        return (input, provider)
    }

    private func load(cpuOnly: Bool) -> MLModel? {
        if cpuOnly == self.cpuOnly, let model { return model }
        let loadModel = { () throws -> MLModel in
            let configuration = MLModelConfiguration()
            // The GPU gives wrong logits and isn't available in the background.
            configuration.computeUnits = cpuOnly ? .cpuOnly : .cpuAndNeuralEngine
            let loaded = try MLModel(contentsOf: self.url, configuration: configuration)
            guard let input = loaded.modelDescription.inputDescriptionsByName["spect"]?.multiArrayConstraint,
                  input.dataType == .float32,
                  let output = loaded.modelDescription.outputDescriptionsByName["logits"]?.multiArrayConstraint,
                  output.dataType == .float32 else {
                throw Unavailable()
            }
            let inputShape = input.shape.map(\.intValue)
            let outputShape = output.shape.map(\.intValue)
            guard inputShape.isEmpty || inputShape == [1, BeatMel.windowFrames, BeatMel.bands],
                  outputShape.isEmpty || outputShape == [1, 2, BeatMel.windowFrames] else {
                throw Unavailable()
            }
            // Swap the model only once the new compute unit loads cleanly, keeping the reusable input tensor.
            self.cpuOnly = cpuOnly
            self.model = loaded
            return loaded
        }
        return cpuOnly ? cpuPolicy.attempt("Beat This!", load: loadModel) : neuralPolicy.attempt("Beat This!", load: loadModel)
    }
}
