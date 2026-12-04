import AVFoundation
import Synchronization
import Testing
@testable import YTMAudio

/// Containers built in code, wrapped as YouTube wraps its Opus and AAC.
enum Fixtures {
    static let rate = 48_000.0

    /// `data` read by the source it sniffs as, in pieces of `piece` bytes
    static func parse(_ data: Data, piece: Int) throws -> any PacketSource {
        let source = try data.withUnsafeBytes { try PacketSources.make(sniffing: $0) }
        var offset = 0
        while offset < data.count {
            let end = min(offset + piece, data.count)
            try data[offset..<end].withUnsafeBytes { try source.parse($0) }
            offset = end
        }
        return source
    }

    static func entries(_ source: any PacketSource) -> [[Int]] {
        source.packets.entries.map { [Int($0.offset), Int($0.size), Int($0.frames)] }
    }

    /// A tone that changes pitch every 10 ms and starts after `silence`
    /// frames, so any frame lost, repeated or shifted shows.
    static func signal(frames: Int, silence: Int = 0) -> [Float] {
        (0..<frames).map { frame in
            guard frame >= silence else { return 0 }
            let step = Double(frame / 480 % 7 + 2)
            return Float(0.4 * sin(Double(frame) * step * 0.01))
        }
    }

    /// Seeded white noise, steady and without a beat; at a quarter of full scale, as Opus overshoots on noise and
    /// louder would reach the limiter.
    static func noise(frames: Int, seed: UInt32) -> [Float] {
        let draw = white(seed)
        return (0..<frames).map { _ in draw() / 2 }
    }

    /// White noise in -0.5..<0.5, the same from each `seed`.
    static func white(_ seed: UInt32) -> () -> Float {
        var seed = seed
        return {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Float(seed >> 8) / Float(1 << 24) - 0.5
        }
    }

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

    struct Encoded {
        var packets: [[UInt8]]
        var leadingFrames: Int
        var cookie: Data?
    }

    static func encode(_ samples: [Float], format id: AudioFormatID, rate: Double = rate) throws -> Encoded {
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
        for (frame, sample) in samples.enumerated() {
            channels[0][frame] = sample
            channels[1][frame] = sample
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

    /// The signal as Opus in WebM, its length set by DiscardPadding on the
    /// last block. `chunked` writes a Segment and Clusters of unknown size, as a live encoder does.
    /// `cues` writes a Cluster a second, each led by `filler` bytes of Void to span blocks, and Cues
    /// before them a millisecond late, as YouTube's are.
    static func opusWebM(_ samples: [Float], chunked: Bool = false, cues: Bool = false, filler: Int = 0) throws -> Data {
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

    /// YouTube's DASH files have no edit list; `edited` adds one giving the
    /// length and the priming, or `editStart` in its place. `indexed` adds a sidx before the fragments
    /// whose first duration is 1,600 frames short, as YouTube's often are. `filler` ends each fragment with that
    /// many bytes of free space, to span blocks.
    static func aacMP4(
        _ samples: [Float], rate: Double = 44_100, edited: Bool = false, editStart: UInt64? = nil, indexed: Bool = false,
        filler: Int = 0
    ) throws -> Data {
        let encoded = try encode(samples, format: kAudioFormatMPEG4AAC, rate: rate)
        let cookie = try #require(encoded.cookie)
        let scale = UInt32(rate)
        let entry = MP4Writer.box("mp4a", [UInt8](repeating: 0, count: 6) + MP4Writer.u16(1) + [UInt8](repeating: 0, count: 8)
            + MP4Writer.u16(2) + MP4Writer.u16(16) + [0, 0, 0, 0] + MP4Writer.u32(scale << 16)
            + MP4Writer.box("esds", [0, 0, 0, 0] + Array(cookie)))
        let table = MP4Writer.box("stbl", MP4Writer.box("stsd", [0, 0, 0, 0] + MP4Writer.u32(1) + entry))
        let media = MP4Writer.box("mdia", MP4Writer.box("mdhd", [0, 0, 0, 0] + MP4Writer.u32(0) + MP4Writer.u32(0) + MP4Writer.u32(scale)
                + MP4Writer.u32(UInt32(encoded.packets.count * 1_024)) + [0, 0, 0, 0])
            + MP4Writer.box("hdlr", [0, 0, 0, 0, 0, 0, 0, 0] + Array("soun".utf8) + [UInt8](repeating: 0, count: 13))
            + MP4Writer.box("minf", table))
        let edits = MP4Writer.box("edts", MP4Writer.box("elst", [1, 0, 0, 0] + MP4Writer.u32(1) + MP4Writer.u64(UInt64(samples.count))
            + MP4Writer.u64(editStart ?? UInt64(encoded.leadingFrames)) + MP4Writer.u16(1) + MP4Writer.u16(0)))
        let track = MP4Writer.box("trak", MP4Writer.box("tkhd", [0, 0, 0, 3] + MP4Writer.u32(0) + MP4Writer.u32(0) + MP4Writer.u32(1)
            + [UInt8](repeating: 0, count: 64)) + (edited ? edits : []) + media)
        let movie = MP4Writer.box("moov", MP4Writer.box("mvhd", [0, 0, 0, 0] + MP4Writer.u32(0) + MP4Writer.u32(0) + MP4Writer.u32(scale)
            + [UInt8](repeating: 0, count: 84)) + MP4Writer.box("mvex", MP4Writer.box("trex", [0, 0, 0, 0] + MP4Writer.u32(1)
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

/// Serves a file held in memory, in pieces, as the network would; refuses
/// ranges from `refuseFrom` on at any URL not marked fresh.
struct MemoryByteSource: ByteSource {
    let files: [String: Data]
    var piece = 4_096
    var refuseFrom: Int64?

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let file = files.first { url.absoluteString.contains($0.key) }?.value ?? Data()
        let refused = refuseFrom.map { range.lowerBound >= $0 && !url.absoluteString.contains("fresh") } ?? false
        return AsyncThrowingStream { continuation in
            guard !refused else {
                continuation.finish(throwing: ByteSourceError.refused)
                return
            }
            var offset = Int(range.lowerBound)
            let end = Int(min(range.upperBound, Int64(file.count)))
            while offset < end {
                let next = min(offset + piece, end)
                continuation.yield(file.subdata(in: offset..<next))
                offset = next
            }
            continuation.finish()
        }
    }
}

/// Serves as the source it wraps, noting something of each request
final class RecordingByteSource<Note: Sendable>: ByteSource {
    private let served: any ByteSource
    private let noting: @Sendable (URL, [String: String], Range<Int64>) -> Note
    private let asked = Mutex<[Note]>([])

    init(_ served: any ByteSource, noting: @escaping @Sendable (URL, [String: String], Range<Int64>) -> Note) {
        self.served = served
        self.noting = noting
    }

    var noted: [Note] { asked.withLock { $0 } }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        asked.withLock { $0.append(noting(url, headers, range)) }
        return served.bytes(of: url, headers: headers, range: range)
    }
}

/// Stalls the first request for `stalling` after `after` bytes
final class StallingByteSource: ByteSource {
    private let served: MemoryByteSource
    private let stalling: String
    private let after: Int
    /// Keeps the held request open
    private let state = Mutex<(ranges: [Range<Int64>], held: AsyncThrowingStream<Data, any Error>.Continuation?)>(([], nil))

    init(files: [String: Data], stalling: String, after: Int) {
        served = MemoryByteSource(files: files)
        self.stalling = stalling
        self.after = after
    }

    var ranges: [Range<Int64>] { state.withLock { $0.ranges } }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        guard url.absoluteString.contains(stalling) else { return served.bytes(of: url, headers: headers, range: range) }
        let first = state.withLock { state -> Bool in
            state.ranges.append(range)
            return state.ranges.count == 1
        }
        guard first, let file = served.files[stalling] else { return served.bytes(of: url, headers: headers, range: range) }
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        continuation.yield(file.subdata(in: Int(range.lowerBound)..<after))
        state.withLock { $0.held = continuation }
        return stream
    }
}

/// Holds requests starting at `gated` until `open`
final class GatedByteSource: ByteSource {
    private let file: Data
    private let gated: Int64
    private let state = Mutex<(ranges: [Range<Int64>], held: [(Range<Int64>, AsyncThrowingStream<Data, any Error>.Continuation)], isOpen: Bool)>(
        ([], [], false)
    )

    init(file: Data, gated: Int64) {
        self.file = file
        self.gated = gated
    }

    var ranges: [Range<Int64>] { state.withLock { $0.ranges } }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        let held = state.withLock { state in
            state.ranges.append(range)
            let held = range.lowerBound == gated && !state.isOpen
            if held {
                state.held.append((range, continuation))
            }
            return held
        }
        if !held {
            serve(range, to: continuation)
        }
        return stream
    }

    func open() {
        for (range, continuation) in state.withLock({ state in
            state.isOpen = true
            defer { state.held = [] }
            return state.held
        }) {
            serve(range, to: continuation)
        }
    }

    private func serve(_ range: Range<Int64>, to continuation: AsyncThrowingStream<Data, any Error>.Continuation) {
        var offset = Int(range.lowerBound)
        let end = Int(min(range.upperBound, Int64(file.count)))
        while offset < end {
            let next = min(offset + 4_096, end)
            continuation.yield(file.subdata(in: offset..<next))
            offset = next
        }
        continuation.finish()
    }
}

/// Infinity when there's nothing to compare
func largestError(_ output: some Sequence<Float>, _ expected: some Sequence<Float>) -> Float {
    zip(output, expected).lazy.map { abs($0 - $1) }.max() ?? .infinity
}

func peak(_ samples: some Sequence<Float>) -> Float {
    samples.lazy.map(abs).max() ?? 0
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
    /// Mixes the blend's frames from `position`, each side at a steady gain, as the engine mixes a buffer; a nil side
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

extension Varispeed {
    /// Up to `frames` read at the curve's speeds from `input`'s frame `origin` on, as a track reads its decoder: fed
    /// `piece` frames at a time and handed on at most `take` at a time.
    func read(_ input: (left: [Float], right: [Float]), from origin: Int, frames: Int, piece: Int = 4_096, take: Int = .max) -> (left: [Float], right: [Float]) {
        let reader = Reader(curve: self, from: Int64(origin))
        var (fed, out) = (origin, (left: [Float](), right: [Float]()))
        while out.left.count < frames {
            let ready = reader.render()
            if ready > 0 {
                let count = min(ready, take, frames - out.left.count)
                out.left += UnsafeBufferPointer(start: reader.channels.left, count: count)
                out.right += UnsafeBufferPointer(start: reader.channels.right, count: count)
                reader.consume(count)
            } else if reader.inputEnded {
                break
            } else if fed < input.left.count {
                let end = min(fed + piece, input.left.count)
                let held = StereoBuffer(Array(input.left[fed..<end]), Array(input.right[fed..<end]))
                withExtendedLifetime(held) { reader.append(held.channels, count: held.count) }
                fed = end
            } else {
                reader.endInput()
            }
        }
        return out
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
            refresh: { _ in (url: fresh, headers: [:]) }
        )
    }

    static func fixture(_ name: String, in files: [String: Data], loudnessDB: Float = 0) throws -> AudioItem {
        try fixture(name, length: files[name, default: Data()].count, loudnessDB: loudnessDB)
    }
}
