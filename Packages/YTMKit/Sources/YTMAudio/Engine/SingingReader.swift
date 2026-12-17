import Foundation

/// Keep both CPU models off the playback queue, including when the phone locks.
actor SingingReader: VocalReadingSource {
    private nonisolated let queue = DispatchSerialQueue(label: "Lily.singing", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let events: VocalModel
    private let vocals: VocalModel
    private lazy var eventLifetime = ModelLifetime(queue: queue) { [weak self] in
        self?.assumeIsolated { $0.events.evict() }
    }
    // Only uncertain passages need the larger model. Keep it for the pair of scans.
    private lazy var vocalLifetime = ModelLifetime(queue: queue, idleSeconds: 60) { [weak self] in
        self?.assumeIsolated { $0.vocals.evict() }
    }

    private let hasRefinement: Bool

    init(eventsURL: URL, vocalsURL: URL?) {
        hasRefinement = vocalsURL != nil
        events = VocalModel(.events, url: eventsURL)
        vocals = VocalModel(.vocals, url: vocalsURL)
    }

    nonisolated var wantsStereo: Bool { hasRefinement && MusicReading.allowsRefinement }

    func read(_ audio: VocalAudio) throws -> MusicReading {
        try Task.checkCancellation()
        guard MusicReading.allowsPrediction else { throw VocalError.unavailable }
        guard MusicReading.rates.contains(audio.rate), audio.side == nil || audio.side?.count == audio.mono.count else {
            throw VocalError.invalidAudio
        }
        let seconds = Double(audio.mono.count) / audio.rate
        guard seconds >= 1, seconds <= MusicCues.maxSeconds else { throw VocalError.invalidAudio }
        let mix = audio.detectionMix
        guard MusicReading.valid(mix) else { throw VocalError.invalidAudio }
        defer { if events.loaded { eventLifetime.used() } }
        let input = VocalAudio(mono: mix, side: nil, rate: audio.rate)
        let activity = try VocalActivity(events: events.scores(input), seconds: seconds)
        var refinement: [Float]?
        if activity.needsVocals, wantsStereo, audio.side.map(MusicReading.valid) ?? true {
            // Keep the first pass if the optional model can't run.
            refinement = try? vocals.scores(audio)
            if vocals.loaded { vocalLifetime.used() }
        }
        try Task.checkCancellation()
        return MusicReading(cues: try activity.cues(vocals: refinement), seed: nil)
    }

    func evict(ifIdleSince moment: ContinuousClock.Instant) {
        if events.loaded, eventLifetime.lastUse <= moment {
            eventLifetime.clear()
            events.evict()
        }
        if vocals.loaded, vocalLifetime.lastUse <= moment {
            vocalLifetime.clear()
            vocals.evict()
        }
    }
}

/// Compare both models at the planner's resolution, smoothing over roughly 800 ms.
struct VocalActivity {
    private let events: [Float]
    private let offset: Double
    private let seconds: Double
    let needsVocals: Bool

    init(events: [Float], seconds: Double) throws {
        guard seconds >= 1, seconds <= MusicCues.maxSeconds, !events.isEmpty else { throw VocalError.invalidAudio }
        self.seconds = seconds
        let count = Int((seconds * MusicCues.ticks).rounded(.up))
        self.events = Self.smooth(events, count: count, rate: 25, radius: 10)
        let peak = self.events.max() ?? 0
        // Clear instrumentals and obvious vocals rarely benefit from a second pass.
        needsVocals = peak >= 0.03 && peak < 0.45
        let kind = VocalSpectrum.Kind.vocals
        offset = max(0, seconds - Double(kind.length) / Double(kind.rate))
    }

    func cues(vocals: [Float]?) throws -> MusicCues {
        let kind = VocalSpectrum.Kind.vocals
        var singing = events.map { $0 >= (needsVocals ? 0.15 : 0.2) }
        let refined = vocals?.count == kind.outputCount
        if needsVocals, refined, let vocals {
            let rate = Double(kind.rate) / Double(kind.hop)
            // Clips under 30 s are zero-padded in the tensor, so clamp smoothing to the real frames.
            let last = max(1, min(vocals.count, Int(((seconds - offset) * rate).rounded(.up)))) - 1
            let radius = 17
            vocals.withUnsafeBufferPointer { scores in
                withUnsafeTemporaryAllocation(of: Float.self, capacity: radius * 2 + 1) { scratch in
                    scratch.initialize(repeating: 0)
                    defer { scratch.deinitialize() }
                    // The extra lead-in on a trimmed tail falls outside the separator's window.
                    for i in events.indices where (Double(i) + 0.5) / MusicCues.ticks >= offset {
                        let confirmed = Self.median(of: scores, last: last, tick: i, rate: rate, radius: radius, offset: offset, scratch: scratch)
                        singing[i] = events[i] * confirmed >= 0.03
                    }
                }
            }
        } else if needsVocals && !singing.contains(true) {
            // Leave weak, unchecked vocals unknown so another play can retry.
            throw VocalError.unavailable
        }
        guard let cues = MusicCues(singing: singing, provisional: needsVocals && !refined) else { throw VocalError.invalidAudio }
        return cues
    }

    private static func smooth(_ scores: [Float], count: Int, rate: Double, radius: Int) -> [Float] {
        guard !scores.isEmpty, count > 0 else { return [] }
        let last = scores.count - 1
        return scores.withUnsafeBufferPointer { source in
            withUnsafeTemporaryAllocation(of: Float.self, capacity: radius * 2 + 1) { scratch in
                scratch.initialize(repeating: 0)
                defer { scratch.deinitialize() }
                return (0..<count).map { tick in
                    median(of: source, last: last, tick: tick, rate: rate, radius: radius, offset: 0, scratch: scratch)
                }
            }
        }
    }

    private static func median(
        of scores: UnsafeBufferPointer<Float>, last: Int, tick: Int, rate: Double, radius: Int, offset: Double,
        scratch: UnsafeMutableBufferPointer<Float>
    ) -> Float {
        var scratch = scratch
        let time = (Double(tick) + 0.5) / MusicCues.ticks - offset
        let start = Int((time * rate).rounded(.toNearestOrEven)) - radius
        let width = scratch.count
        if start >= 0, start + width - 1 <= last, let src = scores.baseAddress, let dst = scratch.baseAddress {
            dst.update(from: src + start, count: width)
        } else {
            for i in 0..<width {
                scratch[i] = scores[min(max(0, start + i), last)]
            }
        }
        scratch.sort()
        return scratch[radius]
    }
}
