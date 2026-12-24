import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

struct ContainerTests {
    @Test func readsUnalignedIntegersAndRejectsInvalidWidthsWithoutAdvancing() throws {
        let bytes = Array(UInt8(0)...16)
        try bytes.withUnsafeBytes { raw in
            for width in 0...8 {
                var reader = ByteReader(raw)
                try reader.skip(1)
                let expected = bytes[1..<(1 + width)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                #expect(try reader.uint(width) == expected)
                #expect(reader.offset == 1 + width)
            }
            var reader = ByteReader(raw)
            try reader.skip(raw.count - 1)
            for width in [-1, 2, 9] {
                #expect(throws: AudioFailure.damaged) { try reader.uint(width) }
            }
            #expect(try reader.uint(1) == 16 && reader.remaining == 0)
        }
    }

    @Test func keepsOnlyForwardSeekPointsWithRepresentableOffsets() {
        var points: [SeekPoint] = []
        for (frame, offset) in [(-1, 1), (0, -1), (0, 4), (0, 5), (2, 4), (3, 2), (5, 9), (6, 1 << 32), (7, 12)] {
            points.appendSeekPoint(frame: Int64(frame), offset: Int64(offset))
        }
        #expect(points.map(\.frame) == [0, 5, 7])
        #expect(points.map(\.offset) == [4, 9, 12])
    }

    @Test(arguments: [false, true])
    func readsOpusFromWebMInAnyPieces(chunked: Bool) throws {
        let samples = Fixtures.signal(frames: 30_000)
        let file = try Fixtures.opusWebM(samples, chunked: chunked)
        let whole = try Fixtures.parse(file, piece: file.count)
        let format = try #require(whole.format)
        #expect(format.isOpus && format.sampleRate == 48_000 && format.description.mChannelsPerFrame == 2)
        #expect(format.leadingFrames == 312)
        #expect(abs((format.duration ?? 0) - Double(samples.count) / 48_000) < 0.001)
        // The music's length, from the packets less pre-skip and the last block's padding.
        #expect(whole.packets.frames - format.leadingFrames - whole.trailingFrames == Int64(samples.count))
        for piece in [1, 3, 7, 4_096] {
            #expect(try Fixtures.entries(Fixtures.parse(file, piece: piece)) == Fixtures.entries(whole), "pieces of \(piece) bytes")
        }
        // Each entry points at its packet's table of contents: 20 ms CELT frames.
        for entry in whole.packets.entries {
            #expect(file[Int(entry.offset)] >> 3 == 31 && entry.frames == 960)
        }
    }

    @Test func readsCompactEBMLHeadersOnlyWhenComplete() throws {
        let cases: [([UInt8], Int64?)] = [
            ([0xA3, 0x80], 0), ([0xA3, 0xFE], 126), ([0xA3, 0xFF], nil),
            ([0xA3, 0x40, 0x7F], 127), ([0xA3, 0x7F, 0xFE], 16_382), ([0xA3, 0x7F, 0xFF], nil),
        ]
        for (bytes, size) in cases {
            for count in bytes.indices {
                #expect(try bytes.prefix(count).withUnsafeBytes(EBML.header) == nil)
            }
            let header = try #require(try bytes.withUnsafeBytes(EBML.header))
            #expect(header.id == EBML.simpleBlock && header.length == bytes.count && header.size == size)
        }
        #expect(throws: AudioFailure.damaged) { try [UInt8(0xA3), 0].withUnsafeBytes(EBML.header) }
    }

    private func webM(block: [UInt8] = [0x81, 0, 0, 0x80, 0xFC], following: [UInt8] = [], codec: String = "A_OPUS") -> Data {
        let head = Array("OpusHead".utf8) + [1, 2, 0x38, 0x01, 0x80, 0xBB, 0, 0, 0, 0, 0]
        let entry = EBMLWriter.uint(EBML.trackNumber, 1) + EBMLWriter.element(EBML.codecID, Array(codec.utf8))
            + EBMLWriter.element(EBML.codecPrivate, head)
        let segment = EBMLWriter.element(EBML.tracks, EBMLWriter.element(EBML.trackEntry, entry))
            + EBMLWriter.element(EBML.cluster, EBMLWriter.element(EBML.simpleBlock, block) + following)
        return Data(EBMLWriter.element(0x1A45_DFA3, []) + EBMLWriter.element(EBML.segment, segment))
    }

    @Test func readsLacedBlocks() throws {
        let packets: [[UInt8]] = [[0xFC] + Array(repeating: 1, count: 300), [0xFC, 2, 3]]
        let file = webM(block: EBMLWriter.block(timecode: 0, packets: packets))
        let source = try Fixtures.parse(file, piece: 5)
        #expect(source.packets.entries.map { Int($0.size) } == [301, 3])
        #expect(source.packets.entries.map { file[Int($0.offset) + 1] } == [1, 2])
    }

    @Test func refusesOtherCodecs() throws {
        let file = webM(codec: "A_VORBIS")
        #expect(throws: AudioFailure.unsupported) { try Fixtures.parse(file, piece: 64) }
        #expect(throws: AudioFailure.unsupported) {
            try Data("RIFF....WAVE".utf8).withUnsafeBytes { try PacketSources.make(sniffing: $0) }
        }
    }

    /// A source resumed at each point lists the packets the whole file does from there on; the index's
    /// times are rounded, so its frames may be a little off theirs.
    @Test func resumesAtEachSeekPointOfCuesAndSidx() throws {
        let samples = Fixtures.signal(frames: 150_000)
        let files = [try Fixtures.opusWebM(samples, cues: true), try Fixtures.aacMP4(samples, indexed: true)]
        let frames: [[Int64]] = [[48, 48_048, 96_048, 144_048], [0, Int64((try Fixtures.encode(samples, format: kAudioFormatMPEG4AAC, rate: 44_100)
            .packets.count / 2) * 1_024 - 1_600)]]
        for (file, expected) in zip(files, frames) {
            let whole = try Fixtures.parse(file, piece: 333)
            #expect(whole.seekPoints.map(\.frame) == expected)
            for point in whole.seekPoints {
                let resumed = whole.resumed(at: point)
                try file[Int(point.offset)...].withUnsafeBytes { try resumed.parse($0) }
                let first = try #require(whole.packets.entries.firstIndex { Int64($0.offset) >= point.offset })
                #expect(Fixtures.entries(resumed) == Array(Fixtures.entries(whole)[first...]), "from \(point.offset)")
                #expect(resumed.packets.firstFrame == point.frame && abs(whole.packets.start(of: first) - point.frame) <= 1_600)
            }
        }
        #expect(try Fixtures.parse(Fixtures.opusWebM(samples), piece: 333).seekPoints.isEmpty, "no Cues")
    }

    @Test func countsOpusFramesFromTheTableOfContents() throws {
        let cases: [([UInt8], Int)] = [
            ([0x00], 480), ([0x08], 960), ([0x18], 2_880), ([0x60], 480), ([0x68], 960),
            ([0x80], 120), ([0xF8], 960), ([0xF9], 1_920), ([0xFB, 0x03], 2_880),
        ]
        for (packet, frames) in cases {
            #expect(try packet.withUnsafeBytes(WebMDemuxer.frames) == frames, "TOC \(packet)")
        }
        #expect(throws: AudioFailure.damaged) { try [UInt8(0xFB), 0x3F].withUnsafeBytes(WebMDemuxer.frames) }
    }

    // MARK: Damaged files fail cleanly

    @Test func aDifferentTracksDiscardPaddingDoesNotTrimTheAudio() throws {
        let other = EBMLWriter.element(EBML.block, [0x82, 0, 0, 0x80, 0xFC])
        let group = EBMLWriter.element(EBML.blockGroup, other + EBMLWriter.uint(EBML.discardPadding, 10_000_000))
        let data = webM(following: group)
        let source = try Fixtures.parse(data, piece: 1)
        #expect(source.packets.count == 1 && source.trailingFrames == 0)
    }

    @Test func refusesLaceSizesPastTheBlock() throws {
        // EBML lacing, 256 packets: the first 2^56 - 1 bytes, each after it the same.
        let sizes: [UInt8] = [0x01] + Array(repeating: 0xFF, count: 7) + Array(repeating: 0xBF, count: 254)
        let file = webM(block: [0x81, 0, 0, 0x86, 0xFF] + sizes + [0xFC, 1, 2])
        #expect(throws: AudioFailure.damaged) { try Fixtures.parse(file, piece: file.count) }
    }

    @Test func readsFixedAndSignedLacesAndRefusesMissingFrames() throws {
        let fixed: [UInt8] = [0x81, 0, 0, 0x84, 1, 0xFC, 1, 0xFC, 2]
        // Sizes of 3, 2 and 4. The second is coded as a difference of -1.
        let signed: [UInt8] = [0x81, 0, 0, 0x86, 2, 0x83, 0xBE, 0xFC, 1, 2, 0xFC, 3, 0xFC, 4, 5, 6]
        for (block, sizes) in [(fixed, [2, 2]), (signed, [3, 2, 4])] {
            let file = webM(block: block)
            for piece in [1, 5, file.count] {
                let packets = try Fixtures.parse(file, piece: piece).packets
                #expect(packets.entries.map { Int($0.size) } == sizes)
                #expect(packets.entries.allSatisfy { file[Int($0.offset)] == 0xFC && $0.frames == 960 })
            }
        }
        for invalid in [fixed + [0], [0x81, 0, 0, 0x80, 0xFB, 0], [0x81, 0, 0, 0x82, 1, 2, 0xFC, 1]] {
            #expect(throws: AudioFailure.damaged) { try Fixtures.parse(webM(block: invalid), piece: 7) }
        }
    }

    private func mp4(then moof: [UInt8]) throws -> Data {
        try Fixtures.aacMP4(Fixtures.signal(frames: 4_096)) + MP4Writer.box("moof", MP4Writer.box("traf", moof))
    }

    @Test func refusesADataOffsetPastTheFile() throws {
        let header = MP4Writer.box("tfhd", [0, 0, 0, 0x01] + MP4Writer.u32(1) + MP4Writer.u64(.max))
        let run = MP4Writer.box("trun", [0, 0, 0, 0x01] + MP4Writer.u32(1) + MP4Writer.u32(8))
        let file = try mp4(then: header + run)
        #expect(throws: AudioFailure.damaged) { try Fixtures.parse(file, piece: file.count) }
    }

    @Test func refusesARunOfMorePacketsThanADay() throws {
        // A byte each, listed in a few bytes.
        let header = MP4Writer.box("tfhd", [0, 0, 0, 0x10] + MP4Writer.u32(1) + MP4Writer.u32(1))
        let run = MP4Writer.box("trun", [0, 0, 0, 0] + MP4Writer.u32(.max))
        let file = try mp4(then: header + run)
        #expect(throws: AudioFailure.damaged) { try Fixtures.parse(file, piece: file.count) }
    }

    @Test func fragmentSizesFollowAllOptionalRunFields() throws {
        let header = MP4Writer.box("tfhd", MP4Writer.u32(0x11) + MP4Writer.u32(1) + MP4Writer.u64(2_000) + MP4Writer.u32(7))
        for fields in UInt32(0)...15 {
            var run = MP4Writer.u32(fields << 8 | 4) + MP4Writer.u32(2) + MP4Writer.u32(0)
            for size in [UInt32(10), 11] {
                if fields & 1 != 0 { run += MP4Writer.u32(1_024) }
                if fields & 2 != 0 { run += MP4Writer.u32(size) }
                if fields & 4 != 0 { run += MP4Writer.u32(0xFF) }
                if fields & 8 != 0 { run += MP4Writer.u32(42) }
            }
            let file = try mp4(then: header + MP4Writer.box("trun", run))
            let entries = try Fixtures.entries(Fixtures.parse(file, piece: 11))
            let sizes = fields & 2 == 0 ? [7, 7] : [10, 11]
            #expect(entries.suffix(2) == [[2_000, sizes[0], 1_024], [2_000 + sizes[0], sizes[1], 1_024]])
            let truncated = try mp4(then: header + MP4Writer.box("trun", Array(run.dropLast())))
            #expect(throws: AudioFailure.damaged) { try Fixtures.parse(truncated, piece: 11) }
        }
    }

    @Test func refusesAnEditPastADay() throws {
        let file = try Fixtures.aacMP4(Fixtures.signal(frames: 4_096), edited: true, editStart: 1 << 63)
        #expect(throws: AudioFailure.damaged) { try Fixtures.parse(file, piece: file.count) }
    }

    @Test func refusesABoxLargerThanItsParent() throws {
        let large = MP4Writer.u32(1) + Array("free".utf8) + MP4Writer.u64(UInt64(Int64.max))
        let file = Data(MP4Writer.box("ftyp", Array("dash".utf8)) + MP4Writer.box("moov", MP4Writer.box("free", []) + large))
        #expect(throws: AudioFailure.damaged) { try Fixtures.parse(file, piece: file.count) }
    }

    @Test func readsAACFromFragmentedMP4() throws {
        let samples = Fixtures.signal(frames: 20_000)
        let encoded = try Fixtures.encode(samples, format: kAudioFormatMPEG4AAC, rate: 44_100)
        let file = try Fixtures.aacMP4(samples)
        let source = try Fixtures.parse(file, piece: 777)
        let format = try #require(source.format)
        #expect(format.description.mFormatID == kAudioFormatMPEG4AAC && format.sampleRate == 44_100)
        #expect(format.leadingFrames == MP4Demuxer.defaultPriming)
        #expect(source.packets.count == encoded.packets.count)
        // Offsets are the packets' place in the file, across both fragments.
        for (entry, packet) in zip(source.packets.entries, encoded.packets) {
            #expect(Array(file[Int(entry.offset)..<Int(entry.offset) + Int(entry.size)]) == packet)
        }
        #expect(try Fixtures.entries(Fixtures.parse(file, piece: 1)) == Fixtures.entries(source))
    }
}
