import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

/// Apple Lossless in an `.m4a`, as AudioToolbox's own encoder writes it
struct ALACTests {
    private static let cases = [(16, 44_100.0), (24, 96_000.0)]

    private func alac(bits: Int, rate: Double) throws -> (file: Data, left: [Float]) {
        try Fixtures.lossless(frames: 30_000, bits: bits, rate: rate, format: kAudioFormatAppleLossless)
    }

    /// The decoder's description and cookie, and the packets, as AudioToolbox's own reader gives them, the rate from
    /// the config as the sample entry's can't hold 96 kHz
    @Test(arguments: cases)
    func readsALACAsAudioToolboxDoes(bits: Int, rate: Double) throws {
        let (file, _) = try alac(bits: bits, rate: rate)
        let source = try Fixtures.parse(file, piece: file.count)
        let format = try #require(source.format)
        try Fixtures.withAudioToolbox(file, as: kAudioFileM4AType) { audioFile in
            var description = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try #require(AudioFileGetProperty(audioFile, kAudioFilePropertyDataFormat, &size, &description) == noErr)
            let ours = format.description
            #expect(ours.mFormatID == description.mFormatID && ours.mFormatFlags == description.mFormatFlags)
            #expect(ours.mFramesPerPacket == description.mFramesPerPacket && ours.mChannelsPerFrame == description.mChannelsPerFrame)
            #expect(ours.mSampleRate == description.mSampleRate && ours.mSampleRate == rate)
            var cookieSize: UInt32 = 0
            try #require(AudioFileGetPropertyInfo(audioFile, kAudioFilePropertyMagicCookieData, &cookieSize, nil) == noErr)
            var cookie = [UInt8](repeating: 0, count: Int(cookieSize))
            try #require(AudioFileGetProperty(audioFile, kAudioFilePropertyMagicCookieData, &cookieSize, &cookie) == noErr)
            #expect(format.cookie == Data(cookie.prefix(Int(cookieSize))))
            #expect(try Fixtures.audioToolboxPackets(from: audioFile, byteCount: file.count) == Fixtures.entries(source).map { Array($0.prefix(2)) })
        }
        #expect(format.leadingFrames == 0 && source.trailingFrames == 0 && source.packets.frames == 30_000)
        for piece in [7, 4_096] {
            #expect(try Fixtures.entries(Fixtures.parse(file, piece: piece)) == Fixtures.entries(source), "pieces of \(piece) bytes")
        }
    }

    @Test(arguments: cases)
    func decodesALACExactly(bits: Int, rate: Double) throws {
        let (file, left) = try alac(bits: bits, rate: rate)
        let decodable = try DecodableFile(file)
        #expect(try decodable.decode() == left)
        let last = Int(decodable.source.packets.start(of: decodable.source.packets.count - 1))
        for target in [1, 4_095, 4_096, 12_345, last] {
            #expect(try decodable.decode(from: Int64(target), limit: 2_000) == Array(left[target...].prefix(2_000)), "seek to \(target)")
        }
    }

    private func checkStereo(_ decoder: PacketDecoder, _ state: PacketDecoder.SourceState, left: [Float]) throws {
        var offset = 0
        while case .frames(let count) = try decoder.supply(state) {
            try #require(offset + count <= left.count)
            let expected = left[offset..<offset + count]
            let right = expected.lazy.map { -$0 }
            let first = UnsafeBufferPointer(start: decoder.samples(0), count: count)
            let second = UnsafeBufferPointer(start: decoder.samples(1), count: count)
            #expect(first.elementsEqual(expected))
            #expect(second.elementsEqual(right))
            decoder.consume(count)
            offset += count
        }
        #expect(offset == left.count)
        #expect(try decoder.supply(state) == .ended)
    }

    @Test func keepsWholePacketsBeforeAShortRead() throws {
        let (file, left) = try alac(bits: 16, rate: 44_100)
        let song = try DecodableFile(file)
        let packets = song.state.packets
        try #require(packets.count >= 2)
        try #require(packets[0].offset + UInt32(packets[0].size) == packets[1].offset)
        // The index promises the whole file but only one byte of the second packet made it to disc
        let short = file.prefix(Int(packets[1].offset) + 1)
        try Fixtures.onDisk(short, named: "Short.m4a") { url in
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let decoder = try PacketDecoder(source: try #require(song.source.format), file: handle)
            try checkStereo(decoder, song.state, left: Array(left.prefix(Int(packets[0].frames))))
        }
    }

    @Test func followsALACPacketOrderAcrossGapsAndSeeks() throws {
        let (file, left) = try alac(bits: 24, rate: 96_000)
        let song = try DecodableFile(file)
        let packets = song.state.packets
        try #require(packets.count >= 7)
        var state = song.state
        state.packets = PacketIndex()
        var expected: [Float] = []
        for index in [2, 3, 0, 1, 5, 6] {
            let packet = packets[index]
            try state.packets.append(offset: Int64(packet.offset), size: Int(packet.size), frames: Int(packet.frames))
            let start = Int(packets.start(of: index))
            expected += left[start..<start + Int(packet.frames)]
        }
        let decoder = try PacketDecoder(source: try #require(song.source.format), file: song.file)
        try checkStereo(decoder, state, left: expected)
        for target in [12_345, 1] {
            decoder.seek(to: 0)
            guard case .frames(let count) = try decoder.supply(state), count > 1 else {
                Issue.record("no audio before the seek")
                return
            }
            decoder.consume(1)
            decoder.seek(to: Int64(target))
            try checkStereo(decoder, state, left: Array(expected[target...]))
        }
    }

    /// The decoder gives no error for a damaged packet, only no frames, so that packet alone is lost and the rest
    /// keeps its time, while four in a row mean the file is broken
    @Test func losesOnlyADamagedPacket() throws {
        let (plain, left) = try alac(bits: 16, rate: 44_100)
        let packets = try Fixtures.parse(plain, piece: plain.count).packets
        func damaging(_ indices: [Int]) -> Data {
            var file = plain
            for index in indices {
                let start = Int(packets[index].offset) + 8
                file.replaceSubrange(start..<start + Int(packets[index].size) - 16, with: [UInt8](repeating: 0x55, count: Int(packets[index].size) - 16))
            }
            return file
        }
        let decodable = try DecodableFile(damaging([3]))
        let decoder = try PacketDecoder(source: try #require(decodable.source.format), file: decodable.file)
        var placed = [Float](repeating: .nan, count: left.count)
        while case .frames(let count) = try decoder.supply(decodable.state) {
            let at = Int(decoder.position)
            try #require(at + count <= placed.count)
            placed.replaceSubrange(at..<at + count, with: UnsafeBufferPointer(start: decoder.samples(0), count: count))
            decoder.consume(count)
        }
        let lost = Int(packets.start(of: 3))..<Int(packets.start(of: 4))
        #expect(decoder.position == left.count)
        #expect(placed.indices.allSatisfy { lost.contains($0) ? placed[$0].isNaN : placed[$0] == left[$0] })
        #expect(throws: AudioFailure.damaged) { try DecodableFile(damaging([2, 3, 4, 5])).decode() }
    }

    @Test func yourFilesTakeIt() throws {
        let (file, _) = try alac(bits: 24, rate: 96_000)
        let tags = try Fixtures.onDisk(file, named: "Artist - Title.m4a") { try FileTags(reading: $0) }
        #expect(tags.format == kAudioFormatAppleLossless && tags.seconds == 30_000 / 96_000 && tags.title == "Title")
    }

    /// More channels, 32 bits, a later version of the config, a rate out of reach or packets too long to list
    @Test func refusesALACItCannotPlay() throws {
        let configs = [
            MP4Writer.alacConfig(channels: 3), MP4Writer.alacConfig(bits: 32), MP4Writer.alacConfig(compatible: 1),
            MP4Writer.alacConfig(rate: 400_000), MP4Writer.alacConfig(frames: 65_536),
        ]
        for config in configs {
            let file = MP4Writer.plain([[1, 2, 3]], entry: MP4Writer.entry(config, rate: 44_100, type: "alac"))
            #expect(throws: AudioFailure.unsupported, "\(config)") { try Fixtures.parse(file, piece: file.count) }
            #expect(throws: AudioFailure.unsupported, "\(config)") {
                try Fixtures.onDisk(file, named: "Song.m4a") { try FileTags(reading: $0) }
            }
        }
    }
}
