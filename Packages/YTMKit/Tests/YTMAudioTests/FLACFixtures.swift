import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

extension Fixtures {
    private struct LosslessKey: Hashable, Sendable {
        let frames: Int
        let bits: Int
        let rate: UInt64
        let format: AudioFormatID
    }

    private struct LosslessFixture: Sendable {
        let file: Data
        let left: [Float]
    }

    private static let losslessCache = CoalescedCache<LosslessKey, LosslessFixture>()

    /// The signal on the left and inverted on the right, rounded to whole steps of `bits` so the round trip is exact,
    /// as AudioToolbox's own encoder writes FLAC in fixed blocks or ALAC in an `.m4a`, with the left as it should decode
    static func lossless(frames: Int, bits: Int, rate: Double, format: AudioFormatID = kAudioFormatFLAC) throws -> (file: Data, left: [Float]) {
        let key = LosslessKey(frames: frames, bits: bits, rate: rate.bitPattern, format: format)
        let cached = try losslessCache.value(for: key) {
            let scale = Float(1 << (bits - 1))
            let levels = signal(frames: frames).map { Int32(($0 * scale).rounded()) }
            let shift = Int32(32 - bits)
            let stored = AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: format, mFormatFlags: try SourceFormat.losslessFlags(bits: bits), mBytesPerPacket: 0,
                mFramesPerPacket: 4_096, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0
            )
            let type = format == kAudioFormatFLAC ? kAudioFileFLACType : kAudioFileM4AType
            var interleaved: [Int32] = []
            interleaved.reserveCapacity(levels.count * 2)
            for level in levels {
                let shifted = level << shift
                interleaved.append(shifted)
                interleaved.append(-shifted)
            }
            let file = try written(interleaved, as: stored, in: type)
            return LosslessFixture(file: file, left: levels.map { Float($0) / scale })
        }
        return (cached.file, cached.left)
    }

    /// Stereo 32 bit `interleaved` as AudioToolbox's own encoder writes it, as afconvert does
    static func written(_ interleaved: [Int32], as stored: AudioStreamBasicDescription, in type: AudioFileTypeID) throws -> Data {
        var (interleaved, stored) = (interleaved, stored)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var created: ExtAudioFileRef?
        try #require(ExtAudioFileCreateWithURL(url as CFURL, type, &stored, nil, AudioFileFlags.eraseFile.rawValue, &created) == noErr)
        let file = try #require(created)
        var client = AudioStreamBasicDescription(
            mSampleRate: stored.mSampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let chosen = ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, size, &client)
        let wrote = interleaved.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return ExtAudioFileWrite(file, UInt32(raw.count / 8), &list)
        }
        let closed = ExtAudioFileDispose(file)
        try #require(chosen == noErr && wrote == noErr && closed == noErr)
        return try Data(contentsOf: url)
    }

    /// `file` as AudioToolbox's own reader of `type` opens it
    static func withAudioToolbox<T>(_ file: Data, as type: AudioFileTypeID = kAudioFileFLACType, _ body: (AudioFileID) throws -> T) throws -> T {
        try onDisk(file, named: "file") { url in
            var opened: AudioFileID?
            try #require(AudioFileOpenURL(url as CFURL, .readPermission, type, &opened) == noErr)
            let audioFile = try #require(opened)
            defer { AudioFileClose(audioFile) }
            return try body(audioFile)
        }
    }

    /// The offset and size of each packet as AudioToolbox's own reader lists them
    static func audioToolboxPackets(_ file: Data, as type: AudioFileTypeID = kAudioFileFLACType) throws -> [[Int]] {
        try withAudioToolbox(file, as: type) { audioFile in
            try audioToolboxPackets(from: audioFile, byteCount: file.count)
        }
    }

    /// The offset and size of each packet from an already-opened AudioToolbox reader
    static func audioToolboxPackets(from audioFile: AudioFileID, byteCount: Int) throws -> [[Int]] {
        var count: UInt64 = 0
        var size = UInt32(MemoryLayout<UInt64>.size)
        try #require(AudioFileGetProperty(audioFile, kAudioFilePropertyAudioDataPacketCount, &size, &count) == noErr)
        var dataOffset: Int64 = 0
        size = UInt32(MemoryLayout<Int64>.size)
        try #require(AudioFileGetProperty(audioFile, kAudioFilePropertyDataOffset, &size, &dataOffset) == noErr)
        var descriptions = [AudioStreamPacketDescription](repeating: AudioStreamPacketDescription(), count: Int(count))
        var buffer = [UInt8](repeating: 0, count: byteCount)
        var bytes = UInt32(buffer.count)
        var packets = UInt32(count)
        try #require(AudioFileReadPacketData(audioFile, false, &bytes, &descriptions, 0, &packets, &buffer) == noErr && packets == count)
        return descriptions.map { [Int(dataOffset + $0.mStartOffset), Int($0.mDataByteSize)] }
    }
}

/// FLAC by hand where AudioToolbox never writes it so, 16 bit at 44.1 kHz in verbatim frames
enum FLACWriter {
    /// Numbered by frame, or with `varies` by first sample, the rate coded or with `deferring` left to STREAMINFO,
    /// `samples` in each of `channels`
    static func frame(_ samples: [Int16], number: Int, varies: Bool = false, deferring: Bool = false, channels: Int = 1) -> [UInt8] {
        var header: [UInt8] = [0xFF, varies ? 0xF9 : 0xF8, deferring ? 0x70 : 0x79, UInt8(channels - 1) << 4 | 0x08]
        header += coded(number) + MP4Writer.u16(UInt16(samples.count - 1))
        header.append(header.withUnsafeBytes { FLAC.crc8($0) })
        var subframe: [UInt8] = []
        subframe.reserveCapacity(1 + samples.count * 2)
        subframe.append(0x02)
        Fixtures.each(0..<samples.count) { index in
            let bits = UInt16(bitPattern: samples[index])
            subframe.append(UInt8(bits >> 8))
            subframe.append(UInt8(bits & 0xFF))
        }
        let body = header + repeatElement(subframe, count: channels).flatMap(\.self)
        return body + MP4Writer.u16(crc16(body))
    }

    static func crc16(_ bytes: some Sequence<UInt8>) -> UInt16 {
        FLAC.crc16Table.withUnsafeBufferPointer { table in
            var crc: UInt16 = 0
            for byte in bytes {
                crc = FLAC.crc16(crc, byte, table)
            }
            return crc
        }
    }

    /// As UTF8 codes characters
    private static func coded(_ value: Int) -> [UInt8] {
        guard value >= 0x80 else { return [UInt8(value)] }
        var tail: [UInt8] = []
        var rest = value
        repeat {
            tail.insert(0x80 | UInt8(rest & 0x3F), at: 0)
            rest >>= 6
        } while rest >= 1 << (6 - tail.count)
        return [UInt8(truncatingIfNeeded: 0xFF << (7 - tail.count)) | UInt8(rest)] + tail
    }

    /// `fLaC` and STREAMINFO, then `blocks`, then `frames`, a `maxFrameSize` of 0 unknown
    static func stream(
        _ frames: [[UInt8]], blockSizes: ClosedRange<Int>, total: Int, channels: Int = 1, bits: Int = 16, rate: Int = 44_100,
        maxFrameSize: Int = 0, blocks: [(type: UInt8, body: [UInt8])] = []
    ) -> Data {
        let packed = UInt64(rate) << 44 | UInt64(channels - 1) << 41 | UInt64(bits - 1) << 36 | UInt64(total)
        var info = MP4Writer.u16(UInt16(blockSizes.lowerBound)) + MP4Writer.u16(UInt16(blockSizes.upperBound))
        info += [UInt8](repeating: 0, count: 3) + MP4Writer.u32(UInt32(maxFrameSize)).dropFirst()
        info += MP4Writer.u64(packed) + [UInt8](repeating: 0, count: 16)
        return Data(Array("fLaC".utf8) + metadata([(0, info)] + blocks) + frames.flatMap(\.self))
    }

    /// `file`'s STREAMINFO with `blocks` after it, then its frames from `audioStart`, all after an ID3v2 tag of `tag`
    /// bytes
    static func rewrapped(_ file: Data, audioStart: Int, blocks: [(type: UInt8, body: [UInt8])], tag: Int) -> Data {
        var bytes: [UInt8] = Array("ID3".utf8) + [4, 0, 0]
        bytes += (0..<4).map { UInt8(tag >> (7 * (3 - $0)) & 0x7F) }
        bytes += [UInt8](repeating: 0, count: tag) + Array("fLaC".utf8)
        return Data(bytes + metadata([(0, Array(file[8..<42]))] + blocks) + file[audioStart...])
    }

    /// The last flagged so
    private static func metadata(_ blocks: [(type: UInt8, body: [UInt8])]) -> [UInt8] {
        blocks.enumerated().flatMap { index, block in
            [block.type | (index == blocks.count - 1 ? 0x80 : 0)] + MP4Writer.u32(UInt32(block.body.count)).dropFirst() + block.body
        }
    }

    /// A PICTURE block's body, of `kind` 3 the front cover
    static func picture(_ image: [UInt8], kind: UInt32 = 3) -> [UInt8] {
        let mime = Array("image/jpeg".utf8)
        return MP4Writer.u32(kind) + MP4Writer.u32(UInt32(mime.count)) + mime + MP4Writer.u32(0) + [UInt8](repeating: 0, count: 16)
            + MP4Writer.u32(UInt32(image.count)) + image
    }

    /// A VORBIS_COMMENT block's body, `count` stated in place of the comments' own
    static func comments(_ comments: [String], count: Int? = nil) -> [UInt8] {
        func length(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let vendor = Array("Lily".utf8)
        return length(vendor.count) + vendor + length(count ?? comments.count)
            + comments.flatMap { length($0.utf8.count) + Array($0.utf8) }
    }
}
