import AudioToolbox
import Foundation

/// FLAC as a `.flac` file holds it, after any ID3v2 tag, its frames carrying no length, so each ends where its CRC
/// checks and the next header follows numbered next, or the last at its last CRC match
final class FLACDemuxer: PacketSource {
    private(set) var format: SourceFormat?
    private(set) var packets = PacketIndex()
    private(set) var seekPoints: [SeekPoint] = []
    private var walker = ElementWalker()
    private var stream: FLAC.StreamInfo?
    /// SEEKTABLE's points, until the first frame they count from is found
    private var table: [SeekPoint] = []
    private var marked = false
    private var lastBlockSeen = false
    /// Out of order metadata, noted as the walker reads it
    private var refusal: AudioFailure?
    /// Where the frames start, once the metadata has been read
    private var audioStart: Int64?
    /// The file offset of the next byte to arrive
    private var position: Int64 = 0
    /// The frame being read, listed once its CRC first checks and moved on at each later match
    private var reading: (offset: Int64, frames: Int, listed: Bool)?
    /// A CRC zero before a sync code that is not the next frame's, a header damaged in its sync code or a tag, where the
    /// frame being read ends unless it reads on to the next frame's header, with the header there unless damaged
    private var held: (offset: Int64, header: FLAC.FrameHeader?)?
    /// First header numbered ahead within the frame being read, taken in its place once its own CRC checks
    private var rival: (offset: Int64, header: FLAC.FrameHeader, crc: UInt16)?
    /// The sample the next frame must start on, numbered as the file numbers them
    private var expected: Int64 = 0
    /// The first frame's sample, above 0 in a file cut from a longer one
    private var base: Int64 = 0
    /// Fixed blocks' size, from the first frame as STREAMINFO's may differ
    private var fixedBlock: Int64?
    /// Nil until the first frame
    private var varies: Bool?
    /// Over the bytes so far of the frame being read
    private var crc: UInt16 = 0
    /// The last bytes of a piece, where a header may start
    private(set) var carry: [UInt8] = []
    /// A tag follows the last frame, so nothing after is read
    private var trailed = false

    var trailingFrames: Int64 {
        guard let total = stream?.totalSamples, total > 0 else { return 0 }
        // Bytes held back show a header cut short only with a sync code
        let cutHeader = carry.first == 0xFF && (carry.count == 1 || carry[1] & 0xFE == 0xF8)
        // A last frame short of STREAMINFO's count read on past its listed end ended at a chance CRC zero, so is cut
        if let reading, reading.listed, held == nil, expected - base < total,
           listedEnd < position - (cutHeader ? Int64(carry.count) : 0) {
            return Int64(reading.frames)
        }
        return max(packets.firstFrame + packets.frames - total, 0)
    }

    func parse(_ bytes: UnsafeRawBufferPointer) throws {
        let start = position
        position += Int64(bytes.count)
        var audio = bytes
        if audioStart == nil {
            try walker.walk(bytes, maxHeaderLength: FLAC.maxBlockHeaderLength, header: FLAC.header, action: action) { header, body, _ in
                try readBlock(header.id, body)
            }
            if let refusal { throw refusal }
            guard let audioStart else { return }
            audio = UnsafeRawBufferPointer(rebasing: bytes[Int(audioStart - start)...])
        }
        guard let stream else { throw AudioFailure.damaged }
        try readFrames(audio, from: position - Int64(audio.count), stream)
    }

    /// Holds the metadata to its order, any ID3v2 tag first, the marker, STREAMINFO, the other blocks, then frames
    private func action(_ header: ElementWalker.Header, _ offset: Int64) -> ElementWalker.Action {
        switch header.id {
        case FLAC.tag where offset == 10:
            return .skip
        case FLAC.marker where !marked:
            marked = true
            return .skip
        case FLAC.audio where lastBlockSeen:
            startAudio(at: offset)
            return .skip
        case let id where id < FLAC.audio && marked && !lastBlockSeen:
            lastBlockSeen = id & 0x80 != 0
            switch id & 0x7F {
            case FLAC.streamInfo where format == nil && header.size == 34:
                return .read
            // Type 127 is forbidden
            case let type where format == nil || type == 0x7F:
                refusal = .damaged
                return .skip
            case FLAC.seekTable where header.size ?? .max <= FLAC.longestSeekTable:
                return .read
            default:
                return .skip
            }
        default:
            refusal = marked ? .damaged : .unsupported
            return .skip
        }
    }

    private func readBlock(_ id: UInt32, _ body: UnsafeRawBufferPointer) throws {
        if id & 0x7F == FLAC.seekTable, let stream {
            table = try FLAC.seekPoints(body, rate: stream.sampleRate)
            return
        }
        let stream = try FLAC.StreamInfo(body)
        self.stream = stream
        format = SourceFormat(description: stream.description, leadingFrames: 0, duration: stream.duration)
    }

    /// The first point is the first frame's, as the engine expects of a container's index
    private func startAudio(at offset: Int64) {
        audioStart = offset
        seekPoints.reserveCapacity(table.count + 1)
        seekPoints.appendSeekPoint(frame: 0, offset: offset)
        for point in table {
            seekPoints.appendSeekPoint(frame: point.frame, offset: offset + point.offset)
        }
        table = []
    }

    func resumed(at point: SeekPoint) -> any PacketSource {
        let source = FLACDemuxer()
        source.format = format
        source.stream = stream
        source.varies = varies
        source.fixedBlock = fixedBlock
        source.base = base
        source.audioStart = point.offset
        source.position = point.offset
        source.expected = base + point.frame
        source.packets = PacketIndex(firstFrame: point.frame)
        return source
    }

    /// Lists the frames in `bytes`, which start at file offset `start`, carrying the last few on when a header may
    /// start in them
    private func readFrames(_ bytes: UnsafeRawBufferPointer, from start: Int64, _ stream: FLAC.StreamInfo) throws {
        if !carry.isEmpty {
            let carried = carry.count
            carry.append(contentsOf: bytes.prefix(FLAC.maxFrameHeaderLength - 1))
            let stop = try carry.withUnsafeBytes { try scan($0, from: start - Int64(carried), upTo: carried, stream) }
            guard stop == carried else {
                // Still short of a header, which only a piece this small leaves
                carry.removeFirst(stop)
                return
            }
            carry.removeAll(keepingCapacity: true)
        }
        let stop = try scan(bytes, from: start, upTo: bytes.count, stream)
        carry.append(contentsOf: bytes[stop...])
    }

    /// Reads `bytes` from file offset `start` up to `limit`, the bytes past it only as a header's, and returns where it
    /// stopped short of a header's bytes, else `limit`
    private func scan(_ bytes: UnsafeRawBufferPointer, from start: Int64, upTo limit: Int, _ stream: FLAC.StreamInfo) throws -> Int {
        guard !trailed else { return limit }
        let total = bytes.count
        return try FLAC.crc16Table.withUnsafeBufferPointer { table in
            var crc = self.crc
            defer { self.crc = crc }
            var index = 0
            while index < limit {
                var rivalCRC = rival?.crc
                while index < limit, crc != 0 {
                    if rivalCRC == nil, limit - index >= 8,
                       let next = FLAC.advance(crc, over: UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self)), table) {
                        crc = next
                        index += 8
                        continue
                    }
                    let byte = bytes[index]
                    if byte == 0xFF, index + 1 == total || bytes[index + 1] & 0xFE == 0xF8 { break }
                    crc = FLAC.crc16(crc, byte, table)
                    if let other = rivalCRC { rivalCRC = FLAC.crc16(other, byte, table) }
                    index += 1
                }
                if let rivalCRC { rival?.crc = rivalCRC }
                guard index < limit else { break }
                let offset = start + Int64(index)
                // Every zero after a CRC match is another match. Move the end once for the entire run.
                // Keep its last three bytes for the four-byte header check, including a damaged sync.
                if crc == 0, rival == nil, let frame = reading, limit - index >= 8,
                   bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self) == 0 {
                    repeat { index += 8 } while limit - index >= 8 && bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self) == 0
                    index -= 3
                    let end = min(start + Int64(index - 1), frame.offset + Int64(stream.longestFrame))
                    if end >= offset { try close(at: end, sure: false, stream) }
                    continue
                }
                let rest = UnsafeRawBufferPointer(rebasing: bytes[index...])
                switch FLAC.candidate(rest, in: stream) {
                case .incomplete:
                    if crc == 0 {
                        try close(at: offset, sure: false, stream)
                    }
                    // Should the file end within the bytes held back, the last frame ends with it
                    var tailCRC = crc
                    for i in index..<total {
                        tailCRC = FLAC.crc16(tailCRC, bytes[i], table)
                    }
                    if tailCRC == 0 {
                        try close(at: start + Int64(total), sure: false, stream)
                    }
                    return index
                case .frame(let header):
                    if try boundary(header, at: offset, zero: crc == 0, stream) {
                        crc = 0
                    }
                // Its frames would restart the numbering
                case .joined:
                    throw AudioFailure.unsupported
                // Only past the samples STREAMINFO counts, when it counts them
                case .trailer where reading != nil && expected - base >= stream.totalSamples:
                    try close(at: offset, sure: false, stream)
                    trailed = true
                    return limit
                // A damaged header, or a tag short of the count as after a file cut from a longer one, ends the frame
                // unless a header follows
                case .damaged where crc == 0, .trailer:
                    try hold(nil, at: offset, stream)
                default:
                    if crc == 0 {
                        try close(at: offset, sure: false, stream)
                    }
                }
                guard reading != nil else { throw AudioFailure.damaged }
                let byte = bytes[index]
                crc = FLAC.crc16(crc, byte, table)
                if let value = rival?.crc {
                    rival?.crc = FLAC.crc16(value, byte, table)
                }
                index += 1
            }
            // The last frame ends at the file's end, where no header follows
            if crc == 0 {
                try close(at: start + Int64(limit), sure: false, stream)
            }
            return limit
        }
    }

    /// Whether a frame begins at `header`, where the frame being read ends at the next frame's header, where a held
    /// frame or a rival proves real with a CRC zero and a header after it, or where reading resumes after damage
    private func boundary(_ header: FLAC.FrameHeader, at offset: Int64, zero: Bool, _ stream: FLAC.StreamInfo) throws -> Bool {
        if zero, follows(header) {
            // A real boundary, so the sound would stop here, as it would at a frame out of sequence before it
            guard header.plays, !heldIsFrame(endingAt: offset, stream) else { throw AudioFailure.unsupported }
            try close(at: offset, sure: true, stream)
        } else if zero, let held, let next = held.header {
            // Numbered ahead it follows an edit, while a restart or a change of format would stop the sound
            guard next.plays, next.varies == varies, sample(of: next) > expected else { throw AudioFailure.unsupported }
            begin(next, at: held.offset)
            return try boundary(header, at: offset, zero: true, stream)
        } else if zero, try hold(header, at: offset, stream) {
            return false
        } else if let rival, rival.crc == 0, header.varies == varies,
                  sample(of: header) == sample(of: rival.header) + Int64(rival.header.blockSize) {
            dropDamaged(before: rival.header, at: rival.offset)
            begin(rival.header, at: rival.offset)
            return try boundary(header, at: offset, zero: true, stream)
        } else if header.plays, resumes(header, stream) {
            // Within the frame being read only a rival, as the frame may yet check
            guard offset >= resync(stream) else {
                rival = rival ?? (offset, header, 0)
                return false
            }
            dropDamaged(before: header, at: offset)
        } else {
            return false
        }
        begin(header, at: offset)
        return true
    }

    /// Unlists the frame being read unless a held end or a frame missing before `header` shows it whole
    private func dropDamaged(before header: FLAC.FrameHeader, at offset: Int64) {
        guard held == nil, reading?.listed == true else { return }
        if sample(of: header) == expected || listedEnd > offset {
            packets.removeLast()
        }
    }

    private var listedEnd: Int64 {
        packets.entries.last.map { Int64($0.offset) + Int64($0.size) } ?? 0
    }

    /// Ends the frame being read at `offset` unless it reads on to the next frame's header, which tells a false sync
    /// within it from its end, so a held end is always where the frame is listed
    @discardableResult
    private func hold(_ header: FLAC.FrameHeader?, at offset: Int64, _ stream: FLAC.StreamInfo) throws -> Bool {
        guard held == nil, let frame = reading, offset - frame.offset <= Int64(stream.longestFrame) else { return false }
        try close(at: offset, sure: false, stream)
        held = (offset, header)
        // Within a frame that ends here, so a false sync
        rival = nil
        return true
    }

    /// A held header delimited by a CRC zero is a frame of its own when its bytes fit its block, a false sync within
    /// a frame running on past them
    private func heldIsFrame(endingAt offset: Int64, _ stream: FLAC.StreamInfo) -> Bool {
        guard let held, let header = held.header else { return false }
        return !header.plays || offset - held.offset <= Int64(stream.verbatim(header.blockSize))
    }

    /// Where a header numbered ahead resumes reading, past the frame being read at its held end or at its longest
    private func resync(_ stream: FLAC.StreamInfo) -> Int64 {
        held?.offset ?? reading.map { $0.offset + Int64(stream.longestFrame) } ?? .max
    }

    /// The first frame sets how the file numbers its samples
    private func begin(_ header: FLAC.FrameHeader, at offset: Int64) {
        if varies == nil {
            varies = header.varies
            fixedBlock = header.varies ? nil : Int64(header.blockSize)
            base = sample(of: header) - packets.firstFrame
        }
        reading = (offset, header.blockSize, false)
        held = nil
        rival = nil
        expected = sample(of: header) + Int64(header.blockSize)
    }

    /// Fixed blocks are numbered by frame
    private func sample(of header: FLAC.FrameHeader) -> Int64 {
        header.varies ? header.number : header.number * (fixedBlock ?? Int64(header.blockSize))
    }

    /// Numbered as the frame after the last, so a false sync within a frame never passes for the next, the first
    /// taken as it comes so a file cut from a longer one plays
    private func follows(_ header: FLAC.FrameHeader) -> Bool {
        guard let varies else { return true }
        return header.varies == varies && sample(of: header) == expected
    }

    /// After damage, a frame numbered ahead within the samples STREAMINFO counts
    private func resumes(_ header: FLAC.FrameHeader, _ stream: FLAC.StreamInfo) -> Bool {
        let first = sample(of: header)
        return header.varies == varies && first >= expected && (stream.totalSamples == 0 || first - base < stream.totalSamples)
    }

    /// Lists the frame being read as ending at `offset`, or moves its end there, though a match not sure leaves a held
    /// end be, and past the longest frame is in data after the last
    private func close(at offset: Int64, sure: Bool, _ stream: FLAC.StreamInfo) throws {
        guard let frame = reading, offset > frame.offset else { return }
        let size = Int(offset - frame.offset)
        guard sure || (held == nil && size <= stream.longestFrame) else { return }
        if frame.listed {
            try packets.resizeLast(to: size)
        } else {
            try packets.append(offset: frame.offset, size: size, frames: frame.frames)
            reading?.listed = true
        }
    }
}
