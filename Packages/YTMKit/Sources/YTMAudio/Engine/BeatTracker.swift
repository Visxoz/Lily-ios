import CoreML
import os

/// Finds the beat in a window's mel, so the engine's tests stand in for the model
protocol BeatTracking: AnyObject, Sendable {
    /// The window's beats and downbeats, nil should they be too few or drift, throws should the model not run
    func seed(_ mel: [Float]) async throws -> Automix.Seed?
    func evict(ifIdleSince moment: ContinuousClock.Instant) async
}

extension BeatTracking {
    func evict(ifIdleSince moment: ContinuousClock.Instant) async {}
}

/// Beat This! compiled for Core ML, on a queue of its own as a prediction blocks and MLModel isn't Sendable
actor BeatTracker: BeatTracking {
    private struct Unavailable: Error {}

    /// Backoff and retry cap so a broken model cannot burn battery retrying on every song
    private static let maxLoadFailures = 3
    private static let retryCooldown = Duration.seconds(30)
    /// Quiet time before the weights are freed, long enough to stay warm across normal songs
    private static let idleEvictSeconds = 300.0

    private nonisolated let queue = DispatchSerialQueue(label: "Lily.beats", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let url: URL
    /// Loaded on demand and retried with cooldown should a transient load fail
    private var model: MLModel?
    private var loadFailures = 0
    private var retryAfter: ContinuousClock.Instant?
    /// Reusable input tensor and feature provider so each window avoids a 768 KB ANE allocation
    private var inputArray: MLMultiArray?
    private var inputProvider: MLDictionaryFeatureProvider?
    private let memoryPressure: any DispatchSourceMemoryPressure
    private var idleEvict: Task<Void, Never>?
    /// Bumped on every load, prediction or eviction so a woken sleep task never wipes a freshly used model
    private var evictToken: UInt64 = 0
    private var lastActivity = ContinuousClock.now

    init(url: URL) {
        self.url = url
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        memoryPressure = source
        // Fires on the actor's own queue, so it's already isolated there
        source.setEventHandler { [weak self] in self?.assumeIsolated { $0.evict() } }
        source.resume()
    }

    deinit {
        idleEvict?.cancel()
        memoryPressure.cancel()
    }

    /// Lets go of the weights under memory pressure or once idle, the next window loading them again
    func evict() {
        evictToken &+= 1
        idleEvict?.cancel()
        idleEvict = nil
        model = nil
        inputArray = nil
        inputProvider = nil
    }

    /// Drops weights for an engine idle stop only if nothing touched the tracker since that stop
    func evict(ifIdleSince moment: ContinuousClock.Instant) {
        guard lastActivity <= moment else { return }
        evict()
    }

    private func evictIfIdle(token: UInt64) {
        guard token == evictToken else { return }
        evict()
    }

    private func scheduleIdleEvict() {
        evictToken &+= 1
        let token = evictToken
        idleEvict?.cancel()
        idleEvict = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleEvictSeconds), tolerance: .seconds(30))
            guard !Task.isCancelled else { return }
            await self?.evictIfIdle(token: token)
        }
    }

    /// Loads ahead of the first window as compiling for the Neural Engine can take 20 s
    func prepare() {
        guard !Task.isCancelled else { return }
        markActive()
        _ = load()
    }

    func seed(_ mel: [Float]) throws -> Automix.Seed? {
        // A window of an item gone is never predicted
        try Task.checkCancellation()
        markActive()
        guard mel.count == BeatMel.windowFrames * BeatMel.bands, let model = load() else { throw Unavailable() }
        let started = Date.now
        let (frames, bands) = (BeatMel.windowFrames, BeatMel.bands)
        let (input, provider) = try reusableInput(frames: frames, bands: bands)
        // Made by `reusableInput` in C order so contiguous, else the window goes unpredicted rather than misread
        let copied = input.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, strides in
            guard strides[1] == bands, strides[2] == 1, buffer.count >= mel.count else { return false }
            _ = buffer.update(fromContentsOf: mel)
            return true
        }
        guard copied else { throw Unavailable() }
        let output = try model.prediction(from: provider)
        guard let logits = output.featureValue(for: "logits")?.multiArrayValue, logits.dataType == .float32,
              logits.shape.map(\.intValue) == [1, 2, frames] else { throw Unavailable() }
        // By strides, as the Neural Engine pads the rows
        let strides = logits.strides.map(\.intValue)
        let rows = logits.withUnsafeBufferPointer(ofType: Float.self) { buffer -> [[Float]] in
            guard strides[2] == 1 else {
                return (0..<2).map { row in (0..<frames).map { buffer[row * strides[1] + $0 * strides[2]] } }
            }
            return (0..<2).map { row in Array(buffer[(row * strides[1])..<(row * strides[1] + frames)]) }
        }
        scheduleIdleEvict()
        Logger.audio.debug("Beat model: a window in \(Date.now.timeIntervalSince(started) * 1_000, format: .fixed(precision: 0)) ms")
        return Automix.seed(beats: rows[0], downbeats: rows[1])
    }

    private func reusableInput(frames: Int, bands: Int) throws -> (MLMultiArray, MLDictionaryFeatureProvider) {
        if let inputArray, let inputProvider { return (inputArray, inputProvider) }
        let input = try MLMultiArray(shape: [1, frames, bands].map { NSNumber(value: $0) }, dataType: .float32)
        let provider = try MLDictionaryFeatureProvider(dictionary: ["spect": input])
        (inputArray, inputProvider) = (input, provider)
        return (input, provider)
    }

    private func markActive() {
        lastActivity = .now
        evictToken &+= 1
        idleEvict?.cancel()
        idleEvict = nil
    }

    private func load() -> MLModel? {
        if let model { return model }
        guard loadFailures < Self.maxLoadFailures else { return nil }
        if let retryAfter, ContinuousClock.now < retryAfter { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else {
            loadFailures = Self.maxLoadFailures
            return nil
        }
        let configuration = MLModelConfiguration()
        // The GPU gives wrong logits, and isn't there in the background
        configuration.computeUnits = .cpuAndNeuralEngine
        let started = Date.now
        do {
            let loaded = try MLModel(contentsOf: url, configuration: configuration)
            model = loaded
            loadFailures = 0
            retryAfter = nil
            scheduleIdleEvict()
            Logger.audio.debug("Beat model: loaded in \(Date.now.timeIntervalSince(started), format: .fixed(precision: 1)) s")
            return loaded
        } catch {
            loadFailures += 1
            retryAfter = ContinuousClock.now + Self.retryCooldown
            Logger.audio.error("Beat model: won't load, \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }
}
