import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

struct FLACTests {
    @Test(arguments: [(16, 44_100.0), (24, 192_000.0)])
    func readsFLACInAnyPieces(bits: Int, rate: Double) throws {
        let (file, _) = try Fixtures.lossless(frames: 30_000, bits: bits, rate: rate)
        let whole = try Fixtures.parse(file, piece: file.count)
        let format = try #require(whole.format)
        #expect(format.description.mFormatID == kAudioFormatFLAC && format.sampleRate == rate && format.description.mChannelsPerFrame == 2)
        #expect(format.bitDepth == bits)
        #expect(format.leadingFrames == 0 && whole.trailingFrames == 0 && format.duration == 30_000 / rate)
        // Fixed blocks counted from the first, the last shorter and ending the file
        let block = Int(try #require(whole.packets.entries.first).frames)
        #expect(whole.packets.frames == 30_000 && whole.packets.entries.dropLast().allSatisfy { Int($0.frames) == block })
        for (index, entry) in whole.packets.entries.enumerated() {
            #expect(whole.packets.start(of: index) == Int64(index * block))
            #expect(file[Int(entry.offset)] == 0xFF && file[Int(entry.offset) + 1] == 0xF8)
        }
        let last = try #require(whole.packets.entries.last)
        #expect(Int(last.offset) + Int(last.size) == file.count)
        // AudioToolbox's encoder states the longest frame exactly
        #expect(whole.packets.entries.map { Int($0.size) }.max() == file[15..<18].reduce(0) { $0 << 8 | Int($1) })
        for piece in [1, 2, 15, 16, 17, 4_096] {
            #expect(try Fixtures.entries(Fixtures.parse(file, piece: piece)) == Fixtures.entries(whole), "pieces of \(piece) bytes")
        }
    }

    @Test(arguments: [(16, 44_100.0), (20, 48_000.0), (24, 192_000.0)])
    func decodesFLACExactly(bits: Int, rate: Double) throws {
        let (file, left) = try Fixtures.lossless(frames: 30_000, bits: bits, rate: rate)
        let decodable = try DecodableFile(file)
        #expect(try decodable.decode() == left)
        for target in [1, 4_095, 4_096, 12_345, 29_000] {
            #expect(try decodable.decode(from: Int64(target), limit: 2_000) == Array(left[target...].prefix(2_000)), "seek to \(target)")
        }
    }

    /// The decoder's flags, and the packets, as AudioToolbox's own FLAC reader gives them
    @Test(arguments: [16, 20, 24])
    func describesFLACAsAudioToolboxReadsIt(bits: Int) throws {
        let (file, _) = try Fixtures.lossless(frames: 10_000, bits: bits, rate: 96_000)
        let source = try Fixtures.parse(file, piece: file.count)
        let format = try #require(source.format)
        try Fixtures.withAudioToolbox(file) { audioFile in
            var description = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try #require(AudioFileGetProperty(audioFile, kAudioFilePropertyDataFormat, &size, &description) == noErr)
            #expect(description.mFormatFlags == format.description.mFormatFlags)
            #expect(description.mFramesPerPacket == format.description.mFramesPerPacket)
            #expect(try Fixtures.audioToolboxPackets(from: audioFile, byteCount: file.count) == Fixtures.entries(source).map { Array($0.prefix(2)) })
        }
    }

    /// One block past the decoder's 8,192 frames of output
    @Test func readsAndDecodesVaryingBlockSizes() throws {
        let blocks = [64, 10_000, 100, 10].map { size in (0..<size).map { Int16($0 * 7_919 % 30_000 - 15_000) } }
        var first = 0
        var frames: [[UInt8]] = []
        for block in blocks {
            frames.append(FLACWriter.frame(block, number: first, varies: true))
            first += block.count
        }
        let file = FLACWriter.stream(frames, blockSizes: 64...10_000, total: first)
        let source = try Fixtures.parse(file, piece: 777)
        #expect(source.format?.description.mFramesPerPacket == 10_000)
        #expect(source.packets.entries.map { Int($0.frames) } == blocks.map(\.count))
        #expect(try Fixtures.entries(Fixtures.parse(file, piece: 3)) == Fixtures.entries(source))
        #expect(try DecodableFile(file).decode() == decoded(blocks))
    }

    /// Behind an ID3v2 tag and a large picture of sync bytes, with three points and a placeholder in its seek table,
    /// decoding exactly from each point's packets alone
    @Test func resumesAtEachPointOfTheSeekTable() throws {
        let (plain, left) = try Fixtures.lossless(frames: 60_000, bits: 16, rate: 44_100)
        let original = try Fixtures.parse(plain, piece: plain.count)
        let audioStart = Int(try #require(original.packets.entries.first).offset)
        let points = [0, 4, 10].map { (frame: original.packets.start(of: $0), offset: Int(original.packets[$0].offset) - audioStart) }
        var table = points.flatMap { MP4Writer.u64(UInt64($0.frame)) + MP4Writer.u64(UInt64($0.offset)) + MP4Writer.u16(4_096) }
        table += MP4Writer.u64(.max) + MP4Writer.u64(0) + MP4Writer.u16(0)
        let picture = [UInt8](repeating: 0xFF, count: 300_000)
        let file = FLACWriter.rewrapped(plain, audioStart: audioStart, blocks: [(3, table), (6, picture)], tag: 1_000)
        let shift = file.count - plain.count
        let whole = try Fixtures.parse(file, piece: 333)
        #expect(Fixtures.entries(whole) == Fixtures.entries(original).map { [$0[0] + shift, $0[1], $0[2]] })
        #expect(whole.seekPoints.map(\.frame) == points.map { $0.frame })
        #expect(whole.seekPoints.map(\.offset) == points.map { Int64($0.offset + audioStart + shift) })
        let decodable = try DecodableFile(file)
        for point in whole.seekPoints.dropFirst() {
            let resumed = whole.resumed(at: point)
            try file[Int(point.offset)...].withUnsafeBytes { try resumed.parse($0) }
            let first = try #require(whole.packets.entries.firstIndex { Int64($0.offset) == point.offset })
            #expect(Fixtures.entries(resumed) == Array(Fixtures.entries(whole)[first...]), "from \(point.offset)")
            #expect(resumed.packets.firstFrame == point.frame)
            let target = Int(point.frame) + 100
            let part = try decodable.decode(from: Int64(target), limit: 2_000, packets: resumed.packets)
            #expect(part == Array(left[target...].prefix(2_000)), "from \(point.offset)")
        }
        #expect(try Fixtures.entries(Fixtures.parse(file, piece: 1)) == Fixtures.entries(whole))
        #expect(try decodable.decode() == left)
    }

    @Test func refusesFLACItCannotPlayRight() throws {
        #expect(throws: AudioFailure.unsupported) {
            try Fixtures.parse(FLACWriter.stream([], blockSizes: 64...64, total: 0, channels: 6), piece: 7)
        }
        #expect(throws: AudioFailure.unsupported) {
            try Fixtures.parse(FLACWriter.stream([], blockSizes: 64...64, total: 0, bits: 8), piece: 7)
        }
        // An ID3v2 tag before MP3
        #expect(throws: AudioFailure.unsupported) {
            try Fixtures.parse(Data(Array("ID3".utf8) + [4, 0, 0, 0, 0, 0, 0, 0xFF, 0xFB, 0x90, 0x00]), piece: 3)
        }
        // A STREAMINFO a byte short
        #expect(throws: AudioFailure.damaged) {
            try Fixtures.parse(Data(Array("fLaC".utf8) + [0x80, 0, 0, 33] + [UInt8](repeating: 0, count: 33)), piece: 5)
        }
        // A first frame whose block size code is reserved
        #expect(throws: AudioFailure.damaged) {
            try Fixtures.parse(FLACWriter.stream([[0xFF, 0xF8, 0x00, 0x08, 0, 0, 0, 0]], blockSizes: 64...64, total: 64), piece: 5)
        }
        for rate in [1, 1_000_000] {
            #expect(throws: AudioFailure.unsupported, "\(rate) Hz") {
                try Fixtures.parse(FLACWriter.stream([], blockSizes: 64...64, total: 0, rate: rate), piece: 7)
            }
        }
        // Past the largest block AudioToolbox decodes
        #expect(throws: AudioFailure.unsupported) {
            try Fixtures.parse(FLACWriter.stream([], blockSizes: 64...32_769, total: 0), piece: 7)
        }
        // A frame leaving its rate to STREAMINFO, first or later, which AudioToolbox would decode as nothing
        let tone = [Int16](repeating: 100, count: 64)
        for deferred in 0..<3 {
            let frames = (0..<3).map { FLACWriter.frame(tone, number: $0, deferring: $0 == deferred) }
            #expect(throws: AudioFailure.unsupported, "frame \(deferred)") {
                try Fixtures.parse(FLACWriter.stream(frames, blockSizes: 64...64, total: 192), piece: 5)
            }
        }
    }

    /// Past the index's 16 bit sizes, whether STREAMINFO says so or the frame shows it
    @Test func refusesFramesOver64KB() throws {
        #expect(throws: AudioFailure.unsupported) {
            try Fixtures.parse(FLACWriter.stream([], blockSizes: 64...64, total: 0, maxFrameSize: 70_000), piece: 7)
        }
        let blocks = [32_768, 64].map { size in (0..<size).map { Int16($0 * 7_919 % 30_000 - 15_000) } }
        let file = FLACWriter.stream(blocks.enumerated().map { FLACWriter.frame($1, number: $0) }, blockSizes: 32_768...32_768, total: 32_832)
        #expect(throws: AudioFailure.unsupported) { try Fixtures.parse(file, piece: 4_096) }
    }

    /// Frames of `size` samples, each its own, so any frame lost or moved shows
    func distinctBlocks(_ count: Int, size: Int = 64) -> [[Int16]] {
        (0..<count).map { block in (0..<size).map { Int16(($0 + 7 * block) * 997 % 20_000 - 10_000) } }
    }

    func decoded(_ blocks: [[Int16]]) -> [Float] {
        blocks.joined().map { Float($0) / 32_768 }
    }

    /// Of `blocks`, framed in `size` bytes each from `start`, only those at `kept` are listed and decoded
    func expectKept(_ kept: [Int], of blocks: [[Int16]], in file: Data, start: Int, size: Int) throws {
        for piece in [1, 7, file.count] {
            let source = try Fixtures.parse(file, piece: piece)
            #expect(Fixtures.entries(source) == kept.map { [start + $0 * size, size, 64] }, "pieces of \(piece) bytes")
        }
        #expect(try DecodableFile(file).decode() == decoded(kept.map { blocks[$0] }))
    }

    /// An edit leaves a gap in the numbering, read on from, while a restart, a frame out of sequence, a change of
    /// channels or a file joined on stops the sound plainly rather than quietly
    @Test func readsAGapButRefusesARestartOrAChangeOfFormat() throws {
        let blocks = distinctBlocks(6)
        let numbers = [0, 1, 2, 5, 6, 7]
        let frames = zip(blocks, numbers).map { FLACWriter.frame($0, number: $1) }
        let file = FLACWriter.stream(frames, blockSizes: 64...64, total: 512)
        let size = frames[0].count
        let start = file.count - frames.joined().count
        try expectKept(Array(0..<6), of: blocks, in: file, start: start, size: size)
        var refused = [[0, 1, 2, 0, 1, 2], [0, 1, 2, 2, 3, 4], [0, 1, 2, 5, 3, 4]].map { numbers in
            FLACWriter.stream(zip(blocks, numbers).map { FLACWriter.frame($0, number: $1) }, blockSizes: 64...64, total: 384)
        }
        // Stereo numbered on, and after a gap
        for order in [[0, 1, 2, 3, 4, 5], numbers] {
            let frames = zip(blocks, order).enumerated().map { FLACWriter.frame($1.0, number: $1.1, channels: $0 < 3 ? 1 : 2) }
            refused.append(FLACWriter.stream(frames, blockSizes: 64...64, total: 512))
        }
        refused.append(file + file)
        for (index, file) in refused.enumerated() {
            for piece in [1, 7, file.count] {
                #expect(throws: AudioFailure.unsupported, "file \(index) in pieces of \(piece) bytes") { try Fixtures.parse(file, piece: piece) }
            }
        }
    }

    /// Cut from a longer file, its frames keep their numbers, and STREAMINFO's block size need not be theirs
    @Test func readsAFileCutFromALongerOne() throws {
        let tone = (0..<64).map { Int16($0 * 997 % 20_000 - 10_000) }
        let frames = (5..<8).map { FLACWriter.frame(tone, number: $0) }
        let size = frames[0].count
        let file = FLACWriter.stream(frames, blockSizes: 4_096...4_096, total: 192)
        let start = file.count - frames.joined().count
        for piece in [1, 5, file.count] {
            let source = try Fixtures.parse(file, piece: piece)
            #expect(Fixtures.entries(source) == (0..<3).map { [start + $0 * size, size, 64] }, "pieces of \(piece) bytes")
            #expect(source.packets.firstFrame == 0 && source.trailingFrames == 0)
        }
        #expect(try DecodableFile(file).decode() == decoded(Array(repeating: tone, count: 3)))
    }

    private func expectZeroPaddingHandled(_ file: Data, left: [Float]) throws {
        let zeros = Data(count: 70_000)
        let expectedFrames = try Fixtures.parse(file, piece: 4_096).packets.frames
        for padded in [file + zeros, file + zeros + Self.id3v1] {
            #expect(try Fixtures.parse(padded, piece: 4_096).packets.frames == expectedFrames)
            #expect(try DecodableFile(padded).decode() == left)
        }
    }

    /// Zeros keep the last frame's CRC at zero, so its end moves through them as far as a verbatim frame AudioToolbox takes
    /// whether STREAMINFO's longest frame is unknown, understated or overstated, and a tag after them leaves it there
    @Test(arguments: [0, 100, 65_535])
    func decodesALastFrameFollowedByZeros(maxFrameSize: Int) throws {
        let blocks = distinctBlocks(3)
        let frames = blocks.enumerated().map { FLACWriter.frame($1, number: $0) }
        let file = FLACWriter.stream(frames, blockSizes: 64...64, total: 192, maxFrameSize: maxFrameSize)
        try expectZeroPaddingHandled(file, left: decoded(blocks))
    }

    /// AudioToolbox's own 16 and 24 bit FLAC followed by zeros and a trailing tag still decodes identically
    @Test(arguments: [16, 24])
    func decodesAnAudioToolboxLastFrameFollowedByZeros(bits: Int) throws {
        let (file, left) = try Fixtures.lossless(frames: 30_000, bits: bits, rate: 96_000)
        try expectZeroPaddingHandled(file, left: left)
    }

    static let id3v1 = Data(Array("TAG".utf8) + [UInt8](repeating: 0x20, count: 125))

    /// An APEv2 tag, header, one item and footer, then an ID3v1 tag, as taggers leave them
    static let apeThenID3v1: Data = {
        let little = { (value: UInt32) in Array(MP4Writer.u32(value).reversed()) }
        let item = little(5) + little(0) + Array("Title".utf8) + [0] + Array("Lily!".utf8)
        let frame = { (flags: UInt32) in
            Array("APETAGEX".utf8) + little(2_000) + little(UInt32(item.count + 32)) + little(1) + little(flags) + [UInt8](repeating: 0, count: 8)
        }
        return Data(frame(0xA000_0000) + item + frame(0x8000_0000)) + id3v1
    }()

    /// After AudioToolbox's own last frame, which ends where STREAMINFO's count does
    @Test func readsAFileEndingInTags() throws {
        let (plain, left) = try Fixtures.lossless(frames: 30_000, bits: 16, rate: 44_100)
        let expected = try Fixtures.entries(Fixtures.parse(plain, piece: plain.count))
        for tags in [Self.id3v1, Self.apeThenID3v1, Data(Array("ID3".utf8) + [4, 0, 0, 0, 0, 0, 0])] {
            // Its own CRC after it, so the last frame's would check again past the tag were the tag not seen
            let file = plain + tags + MP4Writer.u16(FLACWriter.crc16(tags))
            for piece in [1, 15, 4_096] {
                let source = try Fixtures.parse(file, piece: piece)
                #expect(Fixtures.entries(source) == expected, "pieces of \(piece) bytes")
                #expect(source.trailingFrames == 0)
            }
            #expect(try DecodableFile(file).decode() == left)
        }
    }

    private static let decoderBlockSizes: [ClosedRange<Int>] = [
        4_096...4_096, 1_152...1_152, 192...192, 64...64, 16...16, 32_768...32_768, 64...4_096, 16...32_768,
    ]

    /// AudioToolbox's decoder opens only 192 to 32,768 frames a packet, so smaller and varying blocks are described
    /// by the largest that opens
    @Test(arguments: [1, 2], decoderBlockSizes)
    func opensADecoder(channels: Int, blockSizes: ClosedRange<Int>) throws {
        let file = FLACWriter.stream([], blockSizes: blockSizes, total: 0, channels: channels)
        let format = try #require(try Fixtures.parse(file, piece: file.count).format)
        #expect(format.description.mFramesPerPacket == UInt32(max(blockSizes.upperBound, 192)))
        _ = try PacketDecoder(source: format, file: .nullDevice)
    }

    @Test func playsAHighRateFLACThroughTheMixerToItsEnd() async throws {
        let (file, _) = try Fixtures.lossless(frames: 96_000, bits: 24, rate: 192_000)
        let playback = OfflinePlayback(files: ["one": file])
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.render(seconds: 1)
        // Half a second at the output's 48 kHz
        #expect(output[1_000..<23_000].contains { abs($0) > 0.1 })
        #expect(output[24_500...].allSatisfy { abs($0) < 1e-4 })
        #expect(playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .finished])
    }
}
