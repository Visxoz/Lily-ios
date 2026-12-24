import AudioToolbox
import Foundation

/// FLAC's stream as RFC 9639 lays it out
enum FLAC {
    /// Ids past a block header's first byte, for what is not a metadata block
    static let tag: UInt32 = 0x100
    static let marker: UInt32 = 0x101
    /// A frame's first byte, which as a block header would be the invalid type 127
    static let audio: UInt32 = 0xFF
    static let streamInfo: UInt32 = 0
    static let seekTable: UInt32 = 3
    /// An ID3v2 tag's
    static let maxBlockHeaderLength = 10
    /// Four bytes from the sync, a coded number of up to seven, block size and rate of up to two each, and the CRC
    static let maxFrameHeaderLength = 16
    /// Thousands of points, more than seeks need, so a larger table is skipped
    static let longestSeekTable: Int64 = 1 << 18

    /// An ID3v2 tag, the `fLaC` marker, a metadata block or the first frame, which runs on to the end
    static func header(_ bytes: UnsafeRawBufferPointer) -> ElementWalker.Header? {
        guard let first = bytes.first else { return nil }
        if first == 0xFF {
            return ElementWalker.Header(id: audio, length: 0, size: nil)
        }
        guard bytes.count >= 4 else { return nil }
        if bytes.prefix(4).elementsEqual("fLaC".utf8) {
            return ElementWalker.Header(id: marker, length: 4, size: 0)
        }
        if bytes.prefix(3).elementsEqual("ID3".utf8) {
            guard bytes.count >= 10 else { return nil }
            // Seven bits a byte, and a flagged footer repeats the header after the tag
            let size = bytes[6..<10].reduce(Int64(0)) { $0 << 7 | Int64($1 & 0x7F) }
            return ElementWalker.Header(id: tag, length: 10, size: size + (bytes[5] & 0x10 == 0 ? 0 : 10))
        }
        let size = bytes[1..<4].reduce(Int64(0)) { $0 << 8 | Int64($1) }
        return ElementWalker.Header(id: UInt32(first), length: 4, size: size)
    }

    struct StreamInfo {
        let maxBlockSize: Int
        let sampleRate: Int
        let channels: Int
        let bitsPerSample: Int
        /// Zero when unknown
        let totalSamples: Int64
        let description: AudioStreamBasicDescription

        init(_ body: UnsafeRawBufferPointer) throws {
            var reader = ByteReader(body)
            let minBlockSize = Int(try reader.uint(2))
            maxBlockSize = Int(try reader.uint(2))
            try reader.skip(3)
            let maxFrameSize = Int(try reader.uint(3))
            let packed = try reader.uint(8)
            sampleRate = Int(packed >> 44)
            channels = Int(packed >> 41 & 0x7) + 1
            bitsPerSample = Int(packed >> 36 & 0x1F) + 1
            totalSamples = Int64(packed & 0xF_FFFF_FFFF)
            guard sampleRate > 0, maxBlockSize >= 16, minBlockSize <= maxBlockSize,
                  Double(totalSamples) <= Double(sampleRate) * SourceFormat.longestSeconds else { throw AudioFailure.damaged }
            // More channels would need their layout mapped, rates outside these leave the engine's buffers empty or huge,
            // and AudioToolbox's decoder takes no larger blocks
            guard channels <= 2, SourceFormat.losslessRates.contains(sampleRate), maxBlockSize <= 32_768 else { throw AudioFailure.unsupported }
            // shortcut: frames over 64 KB refused, widen PacketIndex sizes if hi-res files need it
            guard maxFrameSize <= Int(UInt16.max) else { throw AudioFailure.unsupported }
            description = AudioStreamBasicDescription(
                mSampleRate: Double(sampleRate), mFormatID: kAudioFormatFLAC, mFormatFlags: try SourceFormat.losslessFlags(bits: bitsPerSample),
                mBytesPerPacket: 0,
                // AudioToolbox opens 192 to 32,768 and decodes any block up to it, each by its own header
                mFramesPerPacket: UInt32(max(maxBlockSize, 192)), mBytesPerFrame: 0,
                mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0
            )
        }

        var duration: Double? {
            totalSamples > 0 ? Double(totalSamples) / Double(sampleRate) : nil
        }

        /// Where a frame with no next header after it may end, not STREAMINFO's longest, which may be wrong, as zeros
        /// after the last frame must stay within what AudioToolbox takes
        var longestFrame: Int {
            min(verbatim(maxBlockSize), Int(UInt16.max))
        }

        /// A verbatim frame's length, its side channel a bit wider
        func verbatim(_ blockSize: Int) -> Int {
            FLAC.maxFrameHeaderLength + channels * ((bitsPerSample + 14) / 8)
                + (blockSize * (channels * bitsPerSample + channels - 1) + 7) / 8 + 2
        }
    }

    /// Offsets count from the first frame, and a placeholder's sample, all ones, is past any day
    static func seekPoints(_ body: UnsafeRawBufferPointer, rate: Int) throws -> [SeekPoint] {
        var reader = ByteReader(body)
        var points: [SeekPoint] = []
        points.reserveCapacity(body.count / 18)
        while reader.remaining >= 18 {
            let sample = try reader.uint(8)
            let offset = try reader.uint(8)
            try reader.skip(2)
            guard Double(sample) <= Double(rate) * SourceFormat.longestSeconds, offset <= UInt64(UInt32.max) else { continue }
            points.append(SeekPoint(frame: Int64(sample), offset: Int64(offset)))
        }
        return points
    }

    struct FrameHeader {
        /// The frame's own number, or with varying block sizes its first sample's
        let number: Int64
        let blockSize: Int
        let varies: Bool
        /// Its channels, rate, depth and block size are STREAMINFO's, each stated, as AudioToolbox decodes nothing
        /// from a frame leaving its rate or depth to STREAMINFO
        let plays: Bool
    }

    enum Candidate {
        case frame(FrameHeader)
        /// A frame's sync code with a header that is not valid, or a header that would play with a damaged sync code
        case damaged
        /// An ID3v1, ID3v2 or APEv2 tag, as some files carry after the last frame
        case trailer
        /// Another file's `fLaC`, joined on
        case joined
        case invalid
        /// More bytes are needed to tell
        case incomplete
    }

    /// A frame header at the front of `bytes` whose CRC checks, or a tag
    static func candidate(_ bytes: UnsafeRawBufferPointer, in stream: StreamInfo) -> Candidate {
        guard let first = bytes.first else { return .incomplete }
        switch first {
        case UInt8(ascii: "T"):
            guard bytes.count >= 3 else { return .incomplete }
            return bytes[1] == UInt8(ascii: "A") && bytes[2] == UInt8(ascii: "G") ? .trailer : .invalid
        case UInt8(ascii: "I"):
            guard bytes.count >= 3 else { return .incomplete }
            return bytes[1] == UInt8(ascii: "D") && bytes[2] == UInt8(ascii: "3") ? .trailer : .invalid
        case UInt8(ascii: "A"):
            guard bytes.count >= 8 else { return .incomplete }
            return bytes[1] == UInt8(ascii: "P") && bytes[2] == UInt8(ascii: "E")
                && bytes[3] == UInt8(ascii: "T") && bytes[4] == UInt8(ascii: "A")
                && bytes[5] == UInt8(ascii: "G") && bytes[6] == UInt8(ascii: "E")
                && bytes[7] == UInt8(ascii: "X") ? .trailer : .invalid
        case UInt8(ascii: "f"):
            guard bytes.count >= 4 else { return .incomplete }
            return bytes[1] == UInt8(ascii: "L") && bytes[2] == UInt8(ascii: "a") && bytes[3] == UInt8(ascii: "C")
                ? .joined : .invalid
        default:
            break
        }
        var reader = ByteReader(bytes)
        do {
            let head = try reader.uint(4)
            // A header that would play but for its sync code is a damaged frame's, checked as if the sync were whole
            let synced = head >> 17 == 0x7FFC
            let failed: Candidate = synced ? .damaged : .invalid
            let sizeCode = Int(head >> 12 & 0xF)
            let rateCode = Int(head >> 8 & 0xF)
            let channelCount = channels(Int(head >> 4 & 0xF))
            let depth = depths[Int(head >> 1 & 0x7)]
            guard head & 1 == 0, sizeCode != 0, rateCode != 15, channelCount != 0, depth != nil,
                  let number = try codedNumber(&reader) else { return failed }
            let blockSize: Int
            switch sizeCode {
            case 1: blockSize = 192
            case 2...5: blockSize = 576 << (sizeCode - 2)
            case 6: blockSize = Int(try reader.uint(1)) + 1
            case 7: blockSize = Int(try reader.uint(2)) + 1
            default: blockSize = 1 << sizeCode
            }
            let rate: Int
            switch rateCode {
            case 12: rate = Int(try reader.uint(1)) * 1_000
            case 13: rate = Int(try reader.uint(2))
            case 14: rate = Int(try reader.uint(2)) * 10
            default: rate = rates[rateCode]
            }
            let length = reader.offset
            let sync = withUnsafeBytes(of: UInt16(0xFFF8 | head >> 16 & 1).bigEndian) { crc8($0) }
            let crc = crc8(UnsafeRawBufferPointer(rebasing: bytes[2..<length]), from: sync)
            guard try reader.uint(1) == UInt64(crc) else { return failed }
            let plays = channelCount == stream.channels && depth == stream.bitsPerSample && rate == stream.sampleRate
                && blockSize <= stream.maxBlockSize
            guard synced else { return plays ? .damaged : .invalid }
            return .frame(FrameHeader(number: number, blockSize: blockSize, varies: head >> 16 & 1 == 1, plays: plays))
        } catch {
            return .incomplete
        }
    }

    /// Codes 0 to 11, code 0 taking STREAMINFO's
    private static let rates = [0, 88_200, 176_400, 192_000, 8_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 96_000]
    /// Code 0 takes STREAMINFO's, and code 3 is reserved
    private static let depths: [Int?] = [0, 8, 12, nil, 16, 20, 24, 32]

    /// Codes 8 to 10 are stereo coded as left or right and side, or mid and side
    private static func channels(_ code: Int) -> Int {
        switch code {
        case 0...7: code + 1
        case 8...10: 2
        default: 0
        }
    }

    /// Coded as UTF8 codes characters, stretched to 36 bits, nil when malformed
    private static func codedNumber(_ reader: inout ByteReader) throws -> Int64? {
        let first = UInt8(try reader.uint(1))
        let ones = (~first).leadingZeroBitCount
        guard ones != 0 else { return Int64(first) }
        guard (2...7).contains(ones) else { return nil }
        var value = Int64(first & (0x7F >> ones))
        for _ in 1..<ones {
            let next = UInt8(try reader.uint(1))
            guard next & 0xC0 == 0x80 else { return nil }
            value = value << 6 | Int64(next & 0x3F)
        }
        return value
    }

    /// Slicing by eight. Each successive row advances the previous one by a zero byte.
    static let crc16Table: [UInt16] = {
        var rows = table(polynomial: UInt16(0x8005))
        rows.reserveCapacity(8 * 256)
        for i in 0..<(7 * 256) {
            let crc = rows[i]
            rows.append(crc << 8 ^ rows[Int(crc >> 8)])
        }
        return rows
    }()
    private static let crc8Table = table(polynomial: UInt8(0x07))

    static func crc8(_ bytes: UnsafeRawBufferPointer, from crc: UInt8 = 0) -> UInt8 {
        crc8Table.withUnsafeBufferPointer { table in bytes.reduce(crc) { table[Int($0 ^ $1)] } }
    }

    @inline(__always)
    static func crc16(_ crc: UInt16, _ byte: UInt8, _ table: UnsafeBufferPointer<UInt16>) -> UInt16 {
        crc << 8 ^ table[Int(UInt8(truncatingIfNeeded: crc >> 8) ^ byte)]
    }

    /// Nil if a sync or an intermediate CRC zero needs the bytewise scanner.
    @inline(__always)
    static func advance(_ crc: UInt16, over word: UInt64, _ table: UnsafeBufferPointer<UInt16>) -> UInt16? {
        // A zero byte in the complement is a possible 0xFF sync, including across a word boundary.
        guard (~word &- 0x0101_0101_0101_0101) & word & 0x8080_8080_8080_8080 == 0 else { return nil }
        let input = word ^ (UInt64(crc) << 48)
        // A zero after one or two bytes requires the first byte to match the CRC's high byte.
        guard input >> 56 != 0 else { return nil }
        func term(_ row: Int) -> UInt16 {
            table[row * 256 + Int(input >> (row * 8) & 0xFF)]
        }
        // Each prefix has been advanced by zero bytes to the end of the word. Those steps are
        // reversible, so a zero here means a CRC match at that exact byte, even inside the word.
        let third = term(7) ^ term(6) ^ term(5)
        let fourth = third ^ term(4)
        let fifth = fourth ^ term(3)
        let sixth = fifth ^ term(2)
        let seventh = sixth ^ term(1)
        guard third != 0, fourth != 0, fifth != 0, sixth != 0, seventh != 0 else { return nil }
        return seventh ^ term(0)
    }

    /// Most significant bit first from zero, as both of FLAC's CRCs run
    private static func table<CRC: FixedWidthInteger & UnsignedInteger>(polynomial: CRC) -> [CRC] {
        (0..<256).map { byte in
            (0..<8).reduce(CRC(byte) << (CRC.bitWidth - 8)) { crc, _ in
                crc >> (CRC.bitWidth - 1) == 1 ? crc << 1 ^ polynomial : crc << 1
            }
        }
    }
}
