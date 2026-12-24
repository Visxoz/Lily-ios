import Accelerate
import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import YTMAudio

/// Containers built in code, wrapped as YouTube wraps its Opus and AAC.
enum Fixtures {
    static let rate = 48_000.0

    /// `data` read by the source it sniffs as, in pieces of `piece` bytes
    static func parse(_ data: Data, piece: Int) throws -> any PacketSource {
        try data.withUnsafeBytes { bytes in
            let source = try PacketSources.make(sniffing: bytes)
            var offset = 0
            while offset < bytes.count {
                let end = min(offset + piece, bytes.count)
                try source.parse(UnsafeRawBufferPointer(rebasing: bytes[offset..<end]))
                offset = end
            }
            return source
        }
    }

    static func entries(_ source: any PacketSource) -> [[Int]] {
        source.packets.entries.map { [Int($0.offset), Int($0.size), Int($0.frames)] }
    }

    typealias ContentHash = SHA256Digest

    /// Thread-safe cache that coalesces concurrent builds per key so parallel tests never duplicate encoding.
    final class CoalescedCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
        private final class Entry: Sendable {
            let value = Mutex<Value?>(nil)
        }

        private let entries = Mutex<[Key: Entry]>([:])

        func value(for key: Key, build: () throws -> Value) rethrows -> Value {
            try entry(for: key).value.withLock { cached in
                if let cached { return cached }
                let built = try build()
                cached = built
                return built
            }
        }

        private func entry(for key: Key) -> Entry {
            entries.withLock { map in
                if let existing = map[key] { return existing }
                let created = Entry()
                map[key] = created
                return created
            }
        }
    }

    private struct SignalKey: Hashable, Sendable {
        let frames: Int
        let silence: Int
    }

    private struct EncodeKey: Hashable, Sendable {
        let hash: ContentHash
        let format: AudioFormatID
        let rate: UInt64
    }

    private struct OpusKey: Hashable, Sendable {
        let hash: ContentHash
        let chunked: Bool
        let cues: Bool
        let filler: Int
    }

    private struct AACMP4Key: Hashable, Sendable {
        let hash: ContentHash
        let rate: UInt64
        let edited: Bool
        let editStart: UInt64?
        let indexed: Bool
        let filler: Int
    }

    private static let signalCache = CoalescedCache<SignalKey, [Float]>()
    private static let encodeCache = CoalescedCache<EncodeKey, Encoded>()
    private static let opusCache = CoalescedCache<OpusKey, Data>()
    private static let aacMP4Cache = CoalescedCache<AACMP4Key, Data>()

    /// Hardware-accelerated full-buffer digest so cache keys stay collision-free and fast in debug builds.
    static func sampleHash(_ samples: [Float]) -> ContentHash {
        samples.withUnsafeBytes(bytesHash)
    }

    static func bytesHash(_ bytes: UnsafeRawBufferPointer) -> ContentHash {
        var hasher = SHA256()
        hasher.update(bufferPointer: bytes)
        return hasher.finalize()
    }

    /// Runs `body` over `range`. Debug builds run `for in` over a range some 15 times slower, which adds up a sample at a time
    static func each(_ range: Range<Int>, _ body: (Int) throws -> Void) rethrows {
        var index = range.lowerBound
        let end = range.upperBound
        while index < end {
            try body(index)
            index += 1
        }
    }

    /// `frames` samples, each from its frame
    static func wave(_ frames: Int, _ sample: (Int) -> Float) -> [Float] {
        [Float](unsafeUninitializedCapacity: frames) { buffer, count in
            each(0..<frames) { buffer.initializeElement(at: $0, to: sample($0)) }
            count = frames
        }
    }

    /// A tone that changes pitch every 10 ms and starts after `silence`
    /// frames, so any frame lost, repeated or shifted shows.
    static func signal(frames: Int, silence: Int = 0) -> [Float] {
        signalCache.value(for: SignalKey(frames: frames, silence: silence)) {
            wave(frames) { frame in
                guard frame >= silence else { return 0 }
                let step = Double(frame / 480 % 7 + 2)
                return Float(0.4 * sin(Double(frame) * step * 0.01))
            }
        }
    }

    /// Seeded white noise, steady and without a beat, at a quarter of full scale, as Opus overshoots on noise and
    /// louder would reach the limiter.
    static func noise(frames: Int, seed: UInt32) -> [Float] {
        let draw = white(seed)
        return wave(frames) { _ in draw() / 2 }
    }

    /// Deterministic white-noise generator in -0.5..<0.5, value-typed so tight loops avoid closure overhead.
    struct WhiteNoise {
        private var seed: UInt32

        init(seed: UInt32) {
            self.seed = seed
        }

        @inline(__always)
        mutating func next() -> Float {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Float(seed >> 8) / Float(1 << 24) - 0.5
        }
    }

    /// White noise in -0.5..<0.5, the same from each `seed`.
    static func white(_ seed: UInt32) -> () -> Float {
        var rng = WhiteNoise(seed: seed)
        return { rng.next() }
    }

    /// Mono `samples`, as `Track.Meters` downmixes them, handed to `add` `piece` frames at a time, unevenly as decoders hand them
    static func feed(_ samples: [Float], piece: Int = 1_001, into add: (UnsafePointer<Float>, Int) -> Void) {
        samples.withUnsafeBufferPointer { samples in
            guard let base = samples.baseAddress else { return }
            for start in stride(from: 0, to: samples.count, by: piece) {
                add(base + start, min(piece, samples.count - start))
            }
        }
    }

    /// Every pitch class alike, so no key
    static let flatTone = Automix.Tone(chroma: [Float](repeating: 1, count: 12), cents: 0)

    /// Runs a stage of the sound unit over two channels, in place.
    static func stereo(
        _ left: inout [Float], _ right: inout [Float],
        _ stage: (UnsafeMutableBufferPointer<Float>, UnsafeMutableBufferPointer<Float>) -> Void
    ) {
        left.withUnsafeMutableBufferPointer { left in
            right.withUnsafeMutableBufferPointer { right in stage(left, right) }
        }
    }

    /// The same, with `samples` in both channels, keeping the left.
    static func mono(_ samples: inout [Float], _ stage: (UnsafeMutableBufferPointer<Float>, UnsafeMutableBufferPointer<Float>) -> Void) {
        var right = samples
        stereo(&samples, &right, stage)
    }

    // MARK: Opus in WebM

    struct Encoded: Sendable {
        var packets: [[UInt8]]
        var leadingFrames: Int
        var cookie: Data?
    }

    static func encode(_ samples: [Float], format id: AudioFormatID, rate: Double = rate) throws -> Encoded {
        let key = EncodeKey(hash: sampleHash(samples), format: id, rate: rate.bitPattern)
        return try encodeCache.value(for: key) {
            try buildEncoded(samples, format: id, rate: rate)
        }
    }

    private static func buildEncoded(_ samples: [Float], format id: AudioFormatID, rate: Double) throws -> Encoded {
        let pcm = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false))
        var description = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: id, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: id == kAudioFormatOpus ? 960 : 1_024, mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0
        )
        let compressed = try #require(AVAudioFormat(streamDescription: &description))
        let encoder = try #require(AVAudioConverter(from: pcm, to: compressed))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(samples.count)))
        input.frameLength = AVAudioFrameCount(samples.count)
        let channels = try #require(input.floatChannelData)
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            channels[0].update(from: base, count: source.count)
            channels[1].update(from: base, count: source.count)
        }
        var packets: [[UInt8]] = []
        var given = false
        while true {
            let output = AVAudioCompressedBuffer(format: compressed, packetCapacity: 16, maximumPacketSize: encoder.maximumOutputPacketSize)
            var error: NSError?
            let status = encoder.convert(to: output, error: &error) { _, status in
                defer { given = true }
                status.pointee = given ? AVAudioConverterInputStatus.endOfStream : .haveData
                return given ? nil : input
            }
            for index in 0..<Int(output.packetCount) {
                let packet = try #require(output.packetDescriptions?[index])
                packets.append(Array(UnsafeRawBufferPointer(start: output.data + Int(packet.mStartOffset), count: Int(packet.mDataByteSize))))
            }
            if status != .haveData || output.packetCount == 0 {
                break
            }
        }
        return Encoded(packets: packets, leadingFrames: Int(encoder.primeInfo.leadingFrames), cookie: encoder.magicCookie)
    }

    /// The signal as Opus in WebM, its length set by DiscardPadding on the last block, `chunked` sizes Segment and Clusters unknown as live encoders do
    /// `cues` writes a Cluster a second, each led by `filler` bytes of Void to span blocks, and Cues before them a millisecond late as YouTube's are
    static func opusWebM(_ samples: [Float], chunked: Bool = false, cues: Bool = false, filler: Int = 0) throws -> Data {
        let key = OpusKey(hash: sampleHash(samples), chunked: chunked, cues: cues, filler: filler)
        return try opusCache.value(for: key) {
            try buildOpusWebM(samples, chunked: chunked, cues: cues, filler: filler)
        }
    }

    private static func buildOpusWebM(_ samples: [Float], chunked: Bool, cues: Bool, filler: Int) throws -> Data {
        let encoded = try encode(samples, format: kAudioFormatOpus)
        let padding = encoded.packets.count * 960 - encoded.leadingFrames - samples.count
        var head = Array("OpusHead".utf8) + [1, 2]
        head += [UInt8(encoded.leadingFrames & 0xFF), UInt8(encoded.leadingFrames >> 8), 0x80, 0xBB, 0, 0, 0, 0, 0]
        var blocks: [[UInt8]] = []
        for (index, packet) in encoded.packets.enumerated() {
            let block = EBMLWriter.block(timecode: cues ? index % 50 * 20 : index * 20, packets: [packet])
            if index == encoded.packets.count - 1 {
                let nanoseconds = UInt64(Double(padding) / rate * 1e9)
                blocks.append(EBMLWriter.element(EBML.blockGroup, EBMLWriter.uint(EBML.discardPadding, nanoseconds) + EBMLWriter.element(EBML.block, block)))
            } else {
                blocks.append(EBMLWriter.element(EBML.simpleBlock, block))
            }
        }
        let clusters = blocks.flatMap { $0 }
        let info = EBMLWriter.element(EBML.info, EBMLWriter.uint(EBML.timecodeScale, 1_000_000)
            + EBMLWriter.float(EBML.duration, Double(samples.count) / rate * 1_000))
        let entry = EBMLWriter.uint(EBML.trackNumber, 1) + EBMLWriter.element(EBML.codecID, Array("A_OPUS".utf8))
            + EBMLWriter.element(EBML.codecPrivate, head)
        let tracks = EBMLWriter.element(EBML.tracks, EBMLWriter.element(EBML.trackEntry, entry))
        let header = EBMLWriter.element(0x1A45_DFA3, EBMLWriter.element(0x4282, Array("webm".utf8)))
        if cues {
            let seconds = stride(from: 0, to: blocks.count, by: 50).map { first in
                EBMLWriter.element(EBML.cluster, EBMLWriter.uint(0xE7, UInt64(first * 20)) + EBMLWriter.element(0xEC, Array(repeating: 0, count: filler))
                    + blocks[first..<min(first + 50, blocks.count)].flatMap { $0 })
            }
            // Every number takes eight bytes, so the Cues' own size never depends on the positions in them.
            func index(_ positions: [Int]) -> [UInt8] {
                EBMLWriter.element(EBML.cues, positions.enumerated().flatMap { second, position in
                    EBMLWriter.element(EBML.cuePoint, EBMLWriter.uint(EBML.cueTime, UInt64(second * 1_000 + 1))
                        + EBMLWriter.element(EBML.cueTrackPositions, EBMLWriter.uint(0xF7, 1) + EBMLWriter.uint(EBML.cueClusterPosition, UInt64(position))))
                })
            }
            var position = info.count + tracks.count + index(seconds.map { _ in 0 }).count
            let positions = seconds.map { cluster in
                defer { position += cluster.count }
                return position
            }
            return Data(header + EBMLWriter.element(EBML.segment, info + tracks + index(positions) + seconds.flatMap { $0 }))
        }
        let cluster = EBMLWriter.uint(0xE7, 0) + clusters
        let segment = info + tracks + (chunked ? EBMLWriter.unknown(EBML.cluster) + cluster : EBMLWriter.element(EBML.cluster, cluster))
        return Data(header + (chunked ? EBMLWriter.unknown(EBML.segment) + segment : EBMLWriter.element(EBML.segment, segment)))
    }

    // MARK: AAC in fragmented MP4

    /// YouTube's DASH files have no edit list, `edited` adds one giving the length and the priming, or `editStart` in its place
    /// `indexed` adds a sidx before the fragments, its first duration 1,600 frames short as YouTube's often are, `filler` ends each with that many free bytes to span blocks
    static func aacMP4(
        _ samples: [Float], rate: Double = 44_100, edited: Bool = false, editStart: UInt64? = nil, indexed: Bool = false,
        filler: Int = 0
    ) throws -> Data {
        let key = AACMP4Key(
            hash: sampleHash(samples), rate: rate.bitPattern, edited: edited, editStart: editStart, indexed: indexed, filler: filler
        )
        return try aacMP4Cache.value(for: key) {
            try buildAACMP4(samples, rate: rate, edited: edited, editStart: editStart, indexed: indexed, filler: filler)
        }
    }

    private static func buildAACMP4(
        _ samples: [Float], rate: Double, edited: Bool, editStart: UInt64?, indexed: Bool, filler: Int
    ) throws -> Data {
        let encoded = try encode(samples, format: kAudioFormatMPEG4AAC, rate: rate)
        let cookie = try #require(encoded.cookie)
        let scale = UInt32(rate)
        let edits = MP4Writer.edit(length: UInt64(samples.count), start: editStart ?? UInt64(encoded.leadingFrames))
        let track = MP4Writer.track(
            MP4Writer.entry(Array(cookie), rate: scale), scale: scale, duration: UInt32(encoded.packets.count * 1_024), edits: edited ? edits : []
        )
        let movie = MP4Writer.movie(scale: scale, MP4Writer.box("mvex", MP4Writer.box("trex", [0, 0, 0, 0] + MP4Writer.u32(1)
            + MP4Writer.u32(1) + MP4Writer.u32(1_024) + MP4Writer.u32(0) + MP4Writer.u32(0))) + track)
        var file = MP4Writer.box("ftyp", Array("dash".utf8) + [0, 0, 0, 0] + Array("iso6mp41".utf8)) + movie
        let half = encoded.packets.count / 2
        let free = filler > 0 ? MP4Writer.box("free", [UInt8](repeating: 0, count: filler)) : []
        let fragments = [encoded.packets[..<half], encoded.packets[half...]].map { MP4Writer.fragment(Array($0)) + free }
        if indexed {
            let durations = [half * 1_024 - 1_600, (encoded.packets.count - half) * 1_024]
            let references = zip(fragments, durations).flatMap { MP4Writer.u32(UInt32($0.count)) + MP4Writer.u32(UInt32($1)) + MP4Writer.u32(0x9000_0000) }
            file += MP4Writer.box("sidx", [0, 0, 0, 0] + MP4Writer.u32(1) + MP4Writer.u32(scale) + MP4Writer.u32(0) + MP4Writer.u32(0)
                + MP4Writer.u16(0) + MP4Writer.u16(2) + references)
        }
        return Data(file + fragments.flatMap { $0 })
    }
}

enum EBMLWriter {
    static func element(_ id: UInt32, _ body: [UInt8]) -> [UInt8] {
        idBytes(id) + [0x01] + (0..<7).map { UInt8(truncatingIfNeeded: UInt64(body.count) >> (8 * (6 - $0))) } + body
    }

    /// An element whose size is unknown, so its children simply follow.
    static func unknown(_ id: UInt32) -> [UInt8] {
        idBytes(id) + [0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
    }

    static func uint(_ id: UInt32, _ value: UInt64) -> [UInt8] {
        element(id, (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * (7 - $0))) })
    }

    static func float(_ id: UInt32, _ value: Double) -> [UInt8] {
        uint(id, value.bitPattern)
    }

    /// A block of track 1, its packets Xiph-laced when there are several.
    static func block(timecode: Int, packets: [[UInt8]]) -> [UInt8] {
        let header: [UInt8] = [0x81, UInt8(timecode >> 8 & 0xFF), UInt8(timecode & 0xFF)]
        guard packets.count > 1 else { return header + [0x80] + packets[0] }
        var lacing: [UInt8] = [UInt8(packets.count - 1)]
        for packet in packets.dropLast() {
            lacing += [UInt8](repeating: 255, count: packet.count / 255) + [UInt8(packet.count % 255)]
        }
        return header + [0x82] + lacing + packets.flatMap { $0 }
    }

    private static func idBytes(_ id: UInt32) -> [UInt8] {
        let bytes = (0..<4).map { UInt8(truncatingIfNeeded: id >> (8 * (3 - $0))) }
        return Array(bytes.drop { $0 == 0 })
    }
}

enum MP4Writer {
    static func box(_ type: String, _ body: [UInt8]) -> [UInt8] {
        u32(UInt32(body.count + 8)) + Array(type.utf8) + body
    }

    static func u32(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * (3 - $0))) }
    }

    static func u64(_ value: UInt64) -> [UInt8] {
        u32(UInt32(value >> 32)) + u32(UInt32(truncatingIfNeeded: value))
    }

    static func u16(_ value: UInt16) -> [UInt8] {
        [UInt8(value >> 8), UInt8(value & 0xFF)]
    }

    /// The data offset counts from the fragment's start, as YouTube's do.
    static func fragment(_ packets: [[UInt8]]) -> [UInt8] {
        func fragmentBox(dataOffset: UInt32) -> [UInt8] {
            let header = box("tfhd", [0x00, 0x02, 0x00, 0x08] + u32(1) + u32(1_024))
            let run = box("trun", [0, 0, 0x02, 0x01] + u32(UInt32(packets.count)) + u32(dataOffset) + packets.flatMap { u32(UInt32($0.count)) })
            return box("moof", box("mfhd", [0, 0, 0, 0] + u32(1)) + box("traf", header + run))
        }
        let length = UInt32(fragmentBox(dataOffset: 0).count)
        return fragmentBox(dataOffset: length + 8) + box("mdat", packets.flatMap { $0 })
    }
}

/// Maximum absolute difference across `count` paired floats via Accelerate, avoiding debug generic overhead.
private func maxAbsDiff(_ lhs: UnsafePointer<Float>, _ rhs: UnsafePointer<Float>, count: Int) -> Float {
    guard count > 0 else { return .infinity }
    let chunkSize = min(count, 4_096)
    return withUnsafeTemporaryAllocation(of: Float.self, capacity: chunkSize) { scratch -> Float in
        guard let scratchBase = scratch.baseAddress else { return .infinity }
        var worst: Float = 0
        var offset = 0
        while offset < count {
            let length = min(chunkSize, count - offset)
            vDSP_vsub(rhs + offset, 1, lhs + offset, 1, scratchBase, 1, vDSP_Length(length))
            var chunkMax: Float = 0
            vDSP_maxmgv(scratchBase, 1, &chunkMax, vDSP_Length(length))
            var chunkSum: Float = 0
            vDSP_sve(scratchBase, 1, &chunkSum, vDSP_Length(length))
            // `vDSP_maxmgv` ignores NaNs, so check the chunk sum to surface any non-finite values.
            if chunkSum.isNaN {
                return chunkMax.isInfinite ? .infinity : .nan
            }
            if chunkMax > worst { worst = chunkMax }
            offset += length
        }
        return worst
    }
}

/// Infinity when there's nothing to compare
func largestError(_ output: some Sequence<Float>, _ expected: some Sequence<Float>) -> Float {
    let accelerated = output.withContiguousStorageIfAvailable { lhs in
        expected.withContiguousStorageIfAvailable { rhs -> Float in
            let count = min(lhs.count, rhs.count)
            guard count > 0, let lhsBase = lhs.baseAddress, let rhsBase = rhs.baseAddress else {
                return .infinity
            }
            return maxAbsDiff(lhsBase, rhsBase, count: count)
        }
    }.flatMap { $0 }
    if let accelerated { return accelerated }
    var worst: Float = -1
    for (a, b) in zip(output, expected) {
        let diff = abs(a - b)
        if diff.isNaN { return .nan }
        if diff > worst { worst = diff }
    }
    return worst < 0 ? .infinity : worst
}

/// `output` within `tolerance` of `expected` throughout, or an issue saying where and how it isn't
func expectClose(
    _ output: some Sequence<Float>, _ expected: some Sequence<Float>, within tolerance: Float = 1e-6, _ comment: Comment,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let error = largestError(output, expected)
    guard !(error < tolerance) else { return }
    let found = mismatch(Array(output), Array(expected), past: tolerance)
    Issue.record("\(comment.rawValue): off by up to \(error), \(found)", sourceLocation: sourceLocation)
}

/// Where `output` is off, counted from the first frame compared, and whether it fell silent or only moved in time
private func mismatch(_ output: [Float], _ expected: [Float], past tolerance: Float) -> String {
    let off = (0..<min(output.count, expected.count)).filter { !(abs(output[$0] - expected[$0]) < tolerance) }
    guard let first = off.first, let last = off.last else { return "with nothing to compare" }
    let place = { (frame: Int) -> String in String(format: "frame %ld (%.4f s)", frame, Double(frame) / Fixtures.rate) }
    var found = "\(off.count) frames of \(output.count) from \(place(first)) to \(place(last))"
    let silent = output[first...].prefix(while: { $0 == 0 }).count
    if silent > 0 { found += ", silent for the first \(silent)" }
    // Too quiet a stretch would match anywhere
    let probe = output[((first + last) / 2)...].prefix(256)
    guard peak(probe) > 0.01 else { return found }
    let moved = { (shift: Int) -> Bool in
        let start = probe.startIndex + shift
        return start >= 0 && start + probe.count <= expected.count && largestError(probe, expected[start...]) < tolerance
    }
    if let shift = (1...24_000).first(where: { moved($0) || moved(-$0) }) {
        found += ", halfway through them as expected but \(shift) frames \(moved(shift) ? "early" : "late")"
    }
    return found
}

func peak(_ samples: some Sequence<Float>) -> Float {
    if let accelerated = samples.withContiguousStorageIfAvailable({ buffer -> Float in
        guard !buffer.isEmpty, let base = buffer.baseAddress else { return 0 }
        var result: Float = 0
        vDSP_maxmgv(base, 1, &result, vDSP_Length(buffer.count))
        var sum: Float = 0
        vDSP_sve(base, 1, &sum, vDSP_Length(buffer.count))
        if sum.isNaN { return result.isInfinite ? .infinity : .nan }
        return result
    }) {
        return accelerated
    }
    var worst: Float = 0
    for sample in samples {
        let magnitude = abs(sample)
        if magnitude.isNaN { return .nan }
        if magnitude > worst { worst = magnitude }
    }
    return worst
}

/// Largest adjacent sample-to-sample step, or infinity when fewer than two samples exist
func maxStep(_ samples: some Sequence<Float>) -> Float {
    if let accelerated = samples.withContiguousStorageIfAvailable({ buffer -> Float in
        let steps = buffer.count - 1
        guard steps > 0, let base = buffer.baseAddress else { return .infinity }
        return maxAbsDiff(base + 1, base, count: steps)
    }) {
        return accelerated
    }
    var iterator = samples.makeIterator()
    guard var previous = iterator.next() else { return .infinity }
    var worst: Float = -1
    while let next = iterator.next() {
        let step = abs(next - previous)
        if step.isNaN { return .nan }
        if step > worst { worst = step }
        previous = next
    }
    return worst < 0 ? .infinity : worst
}

extension DecodableFile {
    init(_ name: String, in files: [String: Data]) throws {
        try self.init(files[name, default: Data()])
    }
}

/// Two channels held as a decoder holds its frames, for the engine's stages to read and write.
final class StereoBuffer {
    let count: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let pointers: UnsafeMutablePointer<UnsafeMutablePointer<Float>>

    init(_ left: [Float], _ right: [Float]) {
        precondition(left.count == right.count)
        count = left.count
        self.left = .allocate(capacity: max(count, 1))
        self.right = .allocate(capacity: max(count, 1))
        self.left.initialize(from: left, count: count)
        self.right.initialize(from: right, count: count)
        pointers = .allocate(capacity: 2)
        pointers.initialize(from: [self.left, self.right], count: 2)
    }

    convenience init(_ samples: [Float]) {
        self.init(samples, samples)
    }

    deinit {
        left.deallocate()
        right.deallocate()
        pointers.deallocate()
    }

    var channels: Crossfade.Channels { (UnsafePointer(left), UnsafePointer(right)) }
    var output: UnsafePointer<UnsafeMutablePointer<Float>> { UnsafePointer(pointers) }
    var samples: (left: [Float], right: [Float]) {
        (Array(UnsafeBufferPointer(start: left, count: count)), Array(UnsafeBufferPointer(start: right, count: count)))
    }
}

extension Automix.Mixer {
    /// Mixes the blend's frames from `position`, each side at a steady gain, as the engine mixes a buffer, a nil side
    /// has ended.
    func mixed(_ incoming: StereoBuffer?, _ outgoing: StereoBuffer?, at position: Int = 0, gains: (Float, Float) = (1, 1)) -> (left: [Float], right: [Float]) {
        let count = incoming?.count ?? outgoing?.count ?? 0
        let out = StereoBuffer(Array(repeating: 0, count: count))
        let ramp = { (gain: Float) in Crossfade.Ramp(from: gain, to: gain, length: count) }
        // Kept alive while their pointers are read, which an optimised build would not otherwise promise.
        withExtendedLifetime((incoming, outgoing)) {
            mix(
                incoming: incoming?.channels, outgoing: outgoing?.channels, gains: (ramp(gains.0), ramp(gains.1)),
                count: count, at: position, into: out.output, offset: 0
            )
        }
        return out.samples
    }
}

/// Held across the engine's turns so nothing made later can take its place in memory, read on the engine's queue alone
final class Kept<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

extension AudioItem {
    /// An item served by `MemoryByteSource` under `name`, as googlevideo names its files.
    static func fixture(_ name: String, length: Int, id: String? = nil, loudnessDB: Float = 0) throws -> AudioItem {
        let query = "itag=251&clen=\(length)&lmt=1&file=\(name)"
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?\(query)"))
        let fresh = try #require(URL(string: "https://rr2.googlevideo.com/videoplayback?\(query)&n=fresh"))
        return AudioItem(
            id: id ?? name,
            url: url,
            headers: [:],
            contentLength: Int64(length),
            cacheKey: "\(name)-\(UUID().uuidString)",
            loudnessDB: loudnessDB,
            refresh: { _ in (url: fresh, headers: [:], fetch: nil) }
        )
    }

    static func fixture(_ name: String, in files: [String: Data], loudnessDB: Float = 0) throws -> AudioItem {
        try fixture(name, length: files[name, default: Data()].count, loudnessDB: loudnessDB)
    }
}
