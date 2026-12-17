import Accelerate
import Foundation

protocol MusicReadingSource: Sendable {
    var detail: MusicCues.Detail { get }
    func read(_ mono: [Float], rate: Double, rhythm: Bool) async throws -> MusicReading
}

protocol VocalReadingSource: AutomixModel {
    var wantsStereo: Bool { get }
    func read(_ audio: VocalAudio) async throws -> MusicReading
}

extension VocalReadingSource {
    var detail: MusicCues.Detail { wantsStereo ? .singing : .provisional }
}

struct VocalAudio: Sendable {
    let mono: [Float]
    /// Add to mono for the left channel and subtract for the right.
    let side: [Float]?
    let rate: Double

    /// A cancelled downmix must not tell the planner that an audible vocal is silence.
    static func audibleMix(_ mono: UnsafePointer<Float>, left: UnsafePointer<Float>, count: Int) -> UnsafePointer<Float> {
        isQuiet(UnsafeBufferPointer(start: mono, count: count)) ? left : mono
    }

    /// Opposite channels can cancel in mono. Keep the original pair for the stereo model.
    var detectionMix: [Float] {
        guard let side, side.count == mono.count else { return mono }
        if Self.isQuiet(mono) { return side }
        var mix = mono
        // Only copy the mix when part of the window cancels, preserving the stereo pair for refinement.
        for start in stride(from: 0, to: mono.count, by: 1_024) {
            let range = start..<min(start + 1_024, mono.count)
            if Self.isQuiet(mono[range]), !Self.isQuiet(side[range]) {
                mix[range] = side[range]
            }
        }
        return mix
    }

    @concurrent
    func meter() async -> Automix.Meter {
        var meter = Automix.Meter(rate: rate, frames: mono.count)
        meter.add(mono: detectionMix, count: mono.count)
        return meter
    }

    static func isQuiet(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        guard !samples.isEmpty, let base = samples.baseAddress else { return true }
        var peak: Float = 0
        vDSP_maxmgv(base, 1, &peak, vDSP_Length(samples.count))
        guard peak < 1e-6 else { return false }
        // vDSP_maxmgv ignores NaN on Apple Silicon, so check finiteness to match the Sequence overload
        var energy: Float = 0
        vDSP_svesq(base, 1, &energy, vDSP_Length(samples.count))
        return energy.isFinite
    }

    static func isQuiet(_ samples: some Sequence<Float>) -> Bool {
        if let quiet = samples.withContiguousStorageIfAvailable(isQuiet) {
            return quiet
        }
        return samples.allSatisfy { abs($0) < 1e-6 }
    }
}

struct MusicReading: Sendable {
    static let rates = 22_050.0...48_000.0

    static func valid(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return false }
        var energy: Float = 0
        vDSP_svesq(samples, 1, &energy, vDSP_Length(samples.count))
        return energy.isFinite
    }

    static var allowsPrediction: Bool { ProcessInfo.processInfo.thermalState != .critical }

    static var allowsRefinement: Bool {
        let system = ProcessInfo.processInfo
        guard !system.isLowPowerModeEnabled else { return false }
        let state = system.thermalState
        return state == .nominal || state == .fair
    }

    let cues: MusicCues
    let seed: Automix.Seed?
}

/// Keep ordinary streams at their own rate. Convert unusual rates in chunks as the decoder hands them over.
final class MusicSamples {
    final class Channel {
        private let converter: Resampler?
        private let capacity: Int
        private var samples: [Float] = []

        init?(from source: Double, to rate: Double, capacity: Int) {
            if source == rate {
                converter = nil
            } else {
                guard let converter = Resampler(from: source, to: rate) else { return nil }
                self.converter = converter
            }
            self.capacity = capacity
            samples.reserveCapacity(capacity)
        }

        func add(_ input: UnsafePointer<Float>, count: Int) {
            if let converter { converter.add(input, count: count, append) } else { append(input, count) }
        }

        private func append(_ input: UnsafePointer<Float>, _ count: Int) {
            let taken = min(count, capacity - samples.count)
            guard taken > 0 else { return }
            samples.append(contentsOf: UnsafeBufferPointer(start: input, count: taken))
        }

        func finish(limit: Int) -> [Float]? {
            converter?.finish(append)
            // The tail scan can run a few seconds past the last sound.
            if samples.count > limit { samples.removeLast(samples.count - limit) }
            guard !samples.isEmpty, samples.count >= limit - 1 else { return nil }
            return samples
        }
    }

    private let mono: Channel
    private let side: Channel?
    private let rate: Double
    private let scale: Double
    private let sourceFrames: Int

    init?(rate source: Double, frames: Int, stereo: Bool = false) {
        guard source > 0, source.isFinite, frames > 0,
              Double(frames) / source <= MusicCues.maxSeconds else { return nil }
        sourceFrames = frames
        rate = MusicReading.rates.contains(source) ? source : 44_100
        scale = rate / source
        let capacity = Int((Double(frames) * scale).rounded(.up))
        guard let mono = Channel(from: source, to: rate, capacity: capacity) else { return nil }
        self.mono = mono
        side = stereo ? Channel(from: source, to: rate, capacity: capacity) : nil
    }

    func add(_ samples: UnsafePointer<Float>, count: Int, audible: UnsafePointer<Float>? = nil) {
        guard count > 0 else { return }
        // Preserve the mid channel when we also retain the side channel for refinement.
        mono.add(side == nil ? audible ?? samples : samples, count: count)
    }

    /// Once all the meters have read the mix, reuse it for left minus mix, half the channel difference.
    func addSide(left: UnsafePointer<Float>, replacingMono mix: UnsafeMutablePointer<Float>, count: Int) {
        guard let side, count > 0 else { return }
        vDSP_vsub(mix, 1, left, 1, mix, 1, vDSP_Length(count))
        side.add(mix, count: count)
    }

    func finish(frames: Int) -> VocalAudio? {
        guard frames > 0, frames <= sourceFrames else { return nil }
        let limit = Int((Double(frames) * scale).rounded())
        guard let mono = mono.finish(limit: limit) else { return nil }
        let side = side?.finish(limit: limit)
        return VocalAudio(mono: mono, side: side?.count == mono.count ? side : nil, rate: rate)
    }
}

/// One byte per tenth of a second. Timings stay in song time when the two decks run at different rates.
struct MusicCues: Codable, Sendable, Equatable {
    enum Detail: UInt8, Comparable {
        // Keep the original byte values for persisted cues.
        case singing, instruments, phrases, provisional

        static func < (lhs: Self, rhs: Self) -> Bool {
            rhs != .provisional && (lhs == .provisional || lhs.rawValue < rhs.rawValue)
        }
    }

    var detail: Detail
    static let ticks = 10.0
    static let maxSeconds = Automix.tailSeconds + AudioPlayer.silenceTrimSeconds
    private static let sung: UInt8 = 1, bass: UInt8 = 2, drums: UInt8 = 4, phrase: UInt8 = 8, pickup: UInt8 = 16
    private let marks: [UInt8]

    init?(
        seconds: Double, vocals: [Range<Double>], bass: [Range<Double>], drums: [Range<Double>], phrases: [Double],
        detail: Detail = .phrases, confidentOpening: Bool = false
    ) {
        guard seconds > 0, seconds <= Self.maxSeconds else { return nil }
        self.detail = detail
        var flags = [UInt8](repeating: 0, count: Int((seconds * Self.ticks).rounded(.up)))
        Self.mark(vocals, Self.sung, in: &flags)
        if confidentOpening, detail > .singing, Self.startsSung(flags) { flags[0] |= Self.pickup }
        Self.mark(bass, Self.bass, in: &flags)
        Self.mark(drums, Self.drums, in: &flags)
        for point in phrases where point > 0 && point < seconds {
            let tick = Int((point * Self.ticks).rounded())
            if tick < flags.count { flags[tick] |= Self.phrase }
        }
        marks = flags
    }

    /// Give each word one spare tick either side so fades don't clip its edges.
    init?(singing: [Bool], provisional: Bool = false) {
        guard !singing.isEmpty, singing.count <= Int(Self.maxSeconds * Self.ticks) else { return nil }
        detail = provisional ? .provisional : .singing
        marks = singing.indices.map { i in
            let active = singing[i] || (i > 0 && singing[i - 1]) || (i + 1 < singing.count && singing[i + 1])
            return active ? Self.sung : 0
        }
    }

    // Subtracting the song offset can nudge an exact boundary into the next tick.
    private static func tick(_ time: Double) -> Double {
        let value = time * ticks
        return abs(value - value.rounded()) < 1e-8 ? value.rounded() : value
    }

    private static func mark(_ ranges: [Range<Double>], _ bit: UInt8, in flags: inout [UInt8], from origin: Double = 0) {
        let limit = Double(flags.count)
        for span in ranges where !span.isEmpty {
            let start = tick(span.lowerBound - origin)
            let end = tick(span.upperBound - origin)
            guard start < limit, end > 0 else { continue }
            for tick in Int(max(0, start))..<Int(min(limit, end.rounded(.up))) { flags[tick] |= bit }
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let bytes = try container.decode(Data.self)
        guard bytes.count > 1, bytes.count <= Int(Self.maxSeconds * Self.ticks) + 1,
              let first = bytes.first, let detail = Detail(rawValue: first), bytes[1] <= 31, bytes.dropFirst(2).allSatisfy({ $0 <= 15 }) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Music cues")
        }
        self.detail = detail
        marks = Array(bytes.dropFirst())
        if marks[0] & Self.pickup != 0, detail <= .singing || !Self.startsSung(marks) {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Vocal pickup")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        var bytes = Data(capacity: marks.count + 1)
        bytes.append(detail.rawValue)
        bytes.append(contentsOf: marks)
        try container.encode(bytes)
    }

    func voice(rate: Double, frames: Int) -> Automix.Voice {
        guard let first = marks.firstIndex(where: { $0 & Self.sung != 0 }),
              let last = marks.lastIndex(where: { $0 & Self.sung != 0 }) else { return .unsung }
        return .sung(first: Double(first) * rate / Self.ticks, last: min(Double(frames), Double(last + 1) * rate / Self.ticks))
    }

    private func has(_ bit: UInt8, at seconds: Double) -> Bool {
        let tick = seconds * Self.ticks
        guard tick >= 0, tick < Double(marks.count) else { return false }
        return marks[Int(tick)] & bit != 0
    }

    func bass(at seconds: Double) -> Bool { has(Self.bass, at: seconds) }
    func drums(at seconds: Double) -> Bool { has(Self.drums, at: seconds) }
    // Ignore isolated detections padded by a tick on either side.
    var opensWithSinging: Bool {
        detail == .singing ? Self.startsSung(marks) : detail > .singing && marks[0] & Self.pickup != 0
    }

    private static func startsSung(_ marks: [UInt8]) -> Bool {
        guard marks.count >= 4 else { return false }
        let start = marks[0] & sung != 0 ? 0 : 1
        return marks.count >= start + 4 && marks[start..<(start + 4)].allSatisfy { $0 & sung != 0 }
    }
    var hasPhrases: Bool { detail == .phrases && marks.contains { $0 & Self.phrase != 0 } }

    /// Expand the singing once per plan. A short reply can sit in the other singer's pause.
    func vocals(rate: Double, frames: Int, lyrics: [Range<Double>]? = nil, origin: Double = 0) -> [Range<Double>] {
        // Lyric offsets can change while the song plays. Never save them with the audio.
        var marks = self.marks
        if let lyrics { Self.mark(lyrics, Self.sung, in: &marks, from: origin) }
        var spans: [Range<Double>] = []
        var i = 0
        while i < marks.count {
            guard marks[i] & Self.sung != 0 else {
                i += 1
                continue
            }
            let start = Double(i) * rate / Self.ticks
            repeat { i += 1 } while i < marks.count && marks[i] & Self.sung != 0
            let end = min(Double(frames), Double(i) * rate / Self.ticks)
            if start < end { spans.append(start..<end) }
        }
        return spans
    }

    func phrase(near seconds: Double, tolerance: Double) -> Bool {
        guard detail == .phrases, seconds.isFinite, tolerance >= 0 else { return false }
        let low = max(0, Self.tick(seconds - tolerance))
        let high = min(Double(marks.count - 1), Self.tick(seconds + tolerance))
        guard low.rounded(.up) <= high else { return false }
        return marks[Int(low.rounded(.up))...Int(high)].contains { $0 & Self.phrase != 0 }
    }
}
