import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

struct FLACTests {
    @Test(arguments: [(16, 44_100.0), (24, 192_000.0)])
    func readsFLACInAnyPieces(bits: Int, rate: Double) throws {
        let (file, _) = try Fixtures.flac(frames: 30_000, bits: bits, rate: rate)
        let whole = try Fixtures.parse(file, piece: file.count)
        let format = try #require(whole.format)
        #expect(format.description.mFormatID == kAudioFormatFLAC && format.sampleRate == rate && format.description.mChannelsPerFrame == 2)
        #expect(format.leadingFrames == 0 && whole.trailingFrames == 0 && format.duration == 30_000 / rate)
        #expect(format.cookie?.subdata(in: 4..<8) == Data("dfLa".utf8))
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
        let (file, left) = try Fixtures.flac(frames: 30_000, bits: bits, rate: rate)
        let decodable = try DecodableFile(file)
        #expect(try decodable.decode() == left)
        for target in [1, 4_095, 4_096, 12_345, 29_000] {
            #expect(try decodable.decode(from: Int64(target), limit: 2_000) == Array(left[target...].prefix(2_000)), "seek to \(target)")
        }
    }

    /// The decoder's cookie and flags, and the packets, as AudioToolbox's own FLAC reader gives them
    @Test(arguments: [16, 20, 24])
    func describesFLACAsAudioToolboxReadsIt(bits: Int) throws {
        let (file, _) = try Fixtures.flac(frames: 10_000, bits: bits, rate: 96_000)
        let source = try Fixtures.parse(file, piece: file.count)
        let format = try #require(source.format)
        try Fixtures.withAudioToolbox(file) { audioFile in
            var description = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try #require(AudioFileGetProperty(audioFile, kAudioFilePropertyDataFormat, &size, &description) == noErr)
            #expect(description.mFormatFlags == format.description.mFormatFlags)
            #expect(description.mFramesPerPacket == format.description.mFramesPerPacket)
            var cookieSize: UInt32 = 0
            try #require(AudioFileGetPropertyInfo(audioFile, kAudioFilePropertyMagicCookieData, &cookieSize, nil) == noErr)
            var cookie = [UInt8](repeating: 0, count: Int(cookieSize))
            try #require(AudioFileGetProperty(audioFile, kAudioFilePropertyMagicCookieData, &cookieSize, &cookie) == noErr)
            #expect(format.cookie == Data(cookie.prefix(Int(cookieSize))), "AudioToolbox's is \(cookie)")
        }
        #expect(try Fixtures.audioToolboxPackets(file) == Fixtures.entries(source).map { Array($0.prefix(2)) })
    }

    /// `samples` with the one at `index` set so the CRC of frame `number` checks just after it
    private func matching(_ samples: [Int16], at index: Int, number: Int) -> [Int16] {
        var samples = samples
        // Eight bytes of header and one of subframe header come before the samples
        samples[index] = Int16(bitPattern: FLACWriter.crc16(FLACWriter.frame(samples, number: number).prefix(9 + 2 * index)))
        return samples
    }

    /// Four samples whose bytes are a whole header of frame `number`, a false sync within a frame
    private func falseSync(number: Int, deferring: Bool = false) -> [Int16] {
        let header = FLACWriter.frame([0, 0, 0], number: number, deferring: deferring)
        return (0..<4).map { Int16(bitPattern: UInt16(header[2 * $0]) << 8 | UInt16(header[2 * $0 + 1])) }
    }

    /// Frame 0 holds a header numbered as frame 1, frames 1 and 3 a point where their CRC checks within them, frame 2
    /// such a point followed by a header numbered wrongly, and a tag follows with its own CRC match
    @Test func neverEndsAFrameAtAFalseSync() throws {
        let tone = (0..<64).map { Int16($0 * 997 % 20_000 - 10_000) }
        var third = tone
        third.replaceSubrange(21..<25, with: falseSync(number: 5))
        let blocks = [
            Array(tone[..<10]) + falseSync(number: 1) + tone[14...],
            matching(tone, at: 30, number: 1),
            matching(third, at: 20, number: 2),
            matching(Array(tone[..<10]), at: 4, number: 3),
        ]
        let frames = blocks.enumerated().map { FLACWriter.frame($1, number: $0) }
        // Else no reader could tell the false header from the next
        try #require(FLACWriter.crc16(frames[0].prefix(29)) != 0)
        let stream = FLACWriter.stream(frames, blockSizes: 64...64, total: 202)
        let tag = Array("TAG".utf8) + [UInt8](repeating: 0x20, count: 30)
        let file = stream + Data(tag + MP4Writer.u16(FLACWriter.crc16(tag)))
        var offset = stream.count - frames.joined().count
        let expected = zip(frames, blocks).map { frame, block in
            defer { offset += frame.count }
            return [offset, frame.count, block.count]
        }
        for piece in 1...20 {
            #expect(try Fixtures.entries(Fixtures.parse(file, piece: piece)) == expected, "pieces of \(piece) bytes")
        }
        #expect(try DecodableFile(file).decode() == decoded(blocks))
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
        let (plain, left) = try Fixtures.flac(frames: 60_000, bits: 16, rate: 44_100)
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
    private func distinctBlocks(_ count: Int, size: Int = 64) -> [[Int16]] {
        (0..<count).map { block in (0..<size).map { Int16(($0 + 7 * block) * 997 % 20_000 - 10_000) } }
    }

    private func decoded(_ blocks: [[Int16]]) -> [Float] {
        blocks.joined().map { Float($0) / 32_768 }
    }

    /// A corrupt sample byte costs its own frame alone, the next found within it, or with that one corrupt too the
    /// frames starting within a verbatim frame's length, a chance header past it leaving its rate to STREAMINFO passed
    /// over
    @Test(arguments: [[3], [3, 4]])
    func resyncsAfterACorruptFrame(corrupt: [Int]) throws {
        var blocks = distinctBlocks(10)
        blocks[4].replaceSubrange(2..<6, with: falseSync(number: 5, deferring: true))
        let frames = blocks.enumerated().map { FLACWriter.frame($1, number: $0) }
        let size = frames[0].count
        var file = FLACWriter.stream(frames, blockSizes: 64...64, total: 640, maxFrameSize: size)
        let start = file.count - frames.joined().count
        for frame in corrupt {
            file[start + frame * size + 30] ^= 0x55
        }
        let kept = (0..<10).filter { !corrupt.contains($0) }
        for piece in [1, 7, file.count] {
            let source = try Fixtures.parse(file, piece: piece)
            #expect(Fixtures.entries(source) == kept.map { [start + $0 * size, size, 64] }, "pieces of \(piece) bytes")
        }
        #expect(try DecodableFile(file).decode() == decoded(kept.map { blocks[$0] }))
    }

    /// A damaged header costs its own frame alone, as the frame before ends where a sync code follows its CRC zero,
    /// with STREAMINFO's longest frame unknown, or a header damaged only in its sync code, or in both so no header is
    /// seen there
    @Test(arguments: [[4], [0], [0, 4]])
    func keepsTheFrameBeforeADamagedHeader(bytes: [Int]) throws {
        let blocks = distinctBlocks(10)
        let frames = blocks.enumerated().map { FLACWriter.frame($1, number: $0) }
        let size = frames[0].count
        var file = FLACWriter.stream(frames, blockSizes: 64...64, total: 640)
        let start = file.count - frames.joined().count
        // Frame 5's number, which its CRC-8 then fails, or its first sync byte
        for byte in bytes {
            file[start + 5 * size + byte] ^= 0x01
        }
        let kept = (0..<10).filter { $0 != 5 }
        for piece in [1, 7, file.count] {
            let source = try Fixtures.parse(file, piece: piece)
            #expect(Fixtures.entries(source) == kept.map { [start + $0 * size, size, 64] }, "pieces of \(piece) bytes")
        }
        #expect(try DecodableFile(file).decode() == decoded(kept.map { blocks[$0] }))
    }

    /// A frame listed at a CRC zero within it and then found damaged is dropped before a decoder can take it
    @Test func dropsAListedFrameFoundDamaged() throws {
        var blocks = distinctBlocks(10)
        blocks[2] = matching(blocks[2], at: 20, number: 2)
        let frames = blocks.enumerated().map { FLACWriter.frame($1, number: $0) }
        let size = frames[0].count
        var file = FLACWriter.stream(frames, blockSizes: 64...64, total: 640)
        let start = file.count - frames.joined().count
        file[start + 2 * size + 9 + 2 * 40] ^= 0x55
        // Short of frame 4, whose header proves frame 3
        let partial = try Fixtures.parse(file.prefix(start + 4 * size), piece: 1)
        #expect(Fixtures.entries(partial).map { $0[0] } == (0..<3).map { start + $0 * size })
        let decodable = try DecodableFile(file)
        let decoder = try PacketDecoder(source: try #require(partial.format), file: decodable.file)
        let state = PacketDecoder.SourceState(packets: partial.packets, available: Int64(start + 4 * size), complete: false, trailingFrames: 0)
        var out: [Float] = []
        while case .frames(let count) = try decoder.supply(state) {
            out += UnsafeBufferPointer(start: decoder.samples(0), count: count)
            decoder.consume(count)
        }
        #expect(try decoder.supply(state) == .waiting)
        #expect(out == decoded(Array(blocks[..<2])))
        let kept = (0..<10).filter { $0 != 2 }
        #expect(Fixtures.entries(decodable.source) == kept.map { [start + $0 * size, size, 64] })
        #expect(try decodable.decode() == decoded(kept.map { blocks[$0] }))
    }

    /// A file cut short plays and reports the frames before the cut, its last frame left out though listed at a chance
    /// CRC zero, but kept when the cut is at its end or within the next header, after a damaged last header or sync
    /// code, or in a file cut from a longer one that keeps its STREAMINFO, tags after or not, while the whole file
    /// keeps STREAMINFO's length
    @Test func reportsTheLengthACutFilePlays() throws {
        var blocks = distinctBlocks(10)
        // After the chance zero bytes that read as a header but for its sync code, so the cut falls within it
        blocks[4].replaceSubrange(21..<23, with: [0x1234, 0x1908])
        blocks[4] = matching(blocks[4], at: 20, number: 4)
        let frames = blocks.enumerated().map { FLACWriter.frame($1, number: $0) }
        let size = frames[0].count
        let file = FLACWriter.stream(frames, blockSizes: 64...64, total: 640)
        let start = file.count - frames.joined().count
        var damaged = file
        damaged[start + 9 * size + 4] ^= 0x01
        var unsynced = file
        unsynced[start + 9 * size] ^= 0x01
        let cut = distinctBlocks(3)
        let later = cut.enumerated().map { FLACWriter.frame($1, number: $0 + 5) }
        let fromLonger = FLACWriter.stream(later, blockSizes: 64...64, total: 640)
        let cases: [(Data, [[Int16]])] = [
            (file.prefix(start + 4 * size + 9 + 2 * 21 + 4), Array(blocks[..<4])),
            (file.prefix(start + 4 * size + 9 + 2 * 21 + 2), Array(blocks[..<4])), (file, blocks),
            (file.prefix(start + 5 * size), Array(blocks[..<5])),
            (file.prefix(start + 5 * size + 3), Array(blocks[..<5])),
            (damaged, Array(blocks[..<9])), (unsynced, Array(blocks[..<9])), (fromLonger, cut),
            (fromLonger + Self.id3v1, cut), (fromLonger + Self.apeThenID3v1, cut),
        ]
        for (index, (data, played)) in cases.enumerated() {
            let decodable = try DecodableFile(data)
            let decoder = try PacketDecoder(source: try #require(decodable.source.format), file: decodable.file)
            #expect(decoder.length(of: decodable.state) == Int64(played.count * 64), "case \(index)")
            #expect(try decodable.decode() == decoded(played), "case \(index)")
            for piece in [1, 7] {
                #expect(try Fixtures.parse(data, piece: piece).trailingFrames == decodable.source.trailingFrames, "case \(index)")
            }
        }
    }

    /// A frame listed whole before a damaged sync code and header is still dropped once a chance CRC zero moves its end
    /// into the rival, as it then overlaps it
    @Test func dropsAListedFrameRunningIntoTheRival() throws {
        var blocks = distinctBlocks(10)
        let size = FLACWriter.frame(blocks[0], number: 0).count
        let build = { (blocks: [[Int16]]) in
            let frames = blocks.enumerated().map { FLACWriter.frame($1, number: $0) }
            var file = FLACWriter.stream(frames, blockSizes: 64...4_096, total: 640)
            // Frame 4's sync code and number, so no header shows there
            file[file.count - 6 * size] ^= 0x55
            file[file.count - 6 * size + 4] ^= 0x55
            return file
        }
        let start = build(blocks).count - 10 * size
        // Frame 3's CRC, run on through the damaged frame 4, zero after sample 10 of the rival frame 5
        let sample = start + 5 * size + 9 + 2 * 10
        blocks[5][10] = Int16(bitPattern: FLACWriter.crc16(build(blocks)[(start + 3 * size)..<sample]))
        let file = build(blocks)
        try #require(FLACWriter.crc16(file[(start + 3 * size)..<(sample + 2)]) == 0)
        let kept = (0..<10).filter { $0 != 3 && $0 != 4 }
        #expect(try Fixtures.entries(Fixtures.parse(file, piece: 7)) == kept.map { [start + $0 * size, size, 64] })
        #expect(try DecodableFile(file).decode() == decoded(kept.map { blocks[$0] }))
    }

    /// A corrupt byte in a compressed frame, or in its sync code, costs that frame alone, however many fit a verbatim
    /// frame's length
    @Test(arguments: [1_000, 0])
    func losesOnlyTheCorruptFrame(byte: Int) throws {
        let (plain, left) = try Fixtures.flac(frames: 60_000, bits: 16, rate: 44_100)
        let whole = try Fixtures.parse(plain, piece: plain.count)
        var file = plain
        file[Int(whole.packets[5].offset) + byte] ^= 0x55
        var kept = Fixtures.entries(whole)
        kept.remove(at: 5)
        for piece in [7, 4_096, file.count] {
            #expect(try Fixtures.entries(Fixtures.parse(file, piece: piece)) == kept, "pieces of \(piece) bytes")
        }
        var expected = left
        expected.removeSubrange(Int(whole.packets.start(of: 5))..<Int(whole.packets.start(of: 6)))
        #expect(try DecodableFile(file).decode() == expected)
    }

    /// A frame whose CRC checks but which the decoder fails costs that frame alone, not the rest of its batch, whether
    /// later in the call after the restart, in a later batch or first in a call, while a failure straight after one
    /// costs the rest of the batch, and blocks of 1,152 straddle the decoder's 8,192 frames of output
    @Test(arguments: [
        (64, [3, 100, 150], [3, 100, 150]), (64, [3, 132], [3, 132]), (64, [3, 4], Array(3..<68)),
        (1_152, [7], [7]), (1_152, [8], [8]), (1_152, [2, 15], [2, 15]),
    ])
    func decodesPastAFrameItCannotDecode(size: Int, failed: [Int], lost: [Int]) throws {
        let blocks = distinctBlocks(200, size: size)
        var frames = blocks.enumerated().map { FLACWriter.frame($1, number: $0) }
        for index in failed {
            // A reserved subframe type, the frame's CRC made to check
            var body = frames[index].dropLast(2)
            body[body.endIndex - 1 - 2 * size] = 0x04
            frames[index] = body + MP4Writer.u16(FLACWriter.crc16(body))
        }
        let decodable = try DecodableFile(FLACWriter.stream(frames, blockSizes: size...size, total: 200 * size))
        #expect(decodable.source.packets.count == 200)
        let kept = blocks.indices.filter { !lost.contains($0) }
        #expect(try decodable.decode() == decoded(kept.map { blocks[$0] }))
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
        for piece in [1, 7, file.count] {
            let source = try Fixtures.parse(file, piece: piece)
            #expect(Fixtures.entries(source) == (0..<6).map { [start + $0 * size, size, 64] }, "pieces of \(piece) bytes")
        }
        #expect(try DecodableFile(file).decode() == decoded(blocks))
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

    /// Zeros keep the last frame's CRC at zero, so its end moves through them as far as a verbatim frame, which
    /// AudioToolbox takes, whether STREAMINFO's longest frame is unknown, understated or overstated, and a tag after
    /// them leaves it there
    @Test(arguments: [0, 100, 65_535])
    func decodesALastFrameFollowedByZeros(maxFrameSize: Int) throws {
        let blocks = distinctBlocks(3)
        let frames = blocks.enumerated().map { FLACWriter.frame($1, number: $0) }
        var files = [(file: FLACWriter.stream(frames, blockSizes: 64...64, total: 192, maxFrameSize: maxFrameSize), left: decoded(blocks))]
        files += try [16, 24].map { try Fixtures.flac(frames: 30_000, bits: $0, rate: 96_000) }
        let zeros = Data(count: 70_000)
        for (file, left) in files {
            for padded in [file + zeros, file + zeros + Self.id3v1] {
                #expect(try Fixtures.parse(padded, piece: 4_096).packets.frames == Fixtures.parse(file, piece: 4_096).packets.frames)
                #expect(try DecodableFile(padded).decode() == left)
            }
        }
    }

    private static let id3v1 = Data(Array("TAG".utf8) + [UInt8](repeating: 0x20, count: 125))

    /// An APEv2 tag, header, one item and footer, then an ID3v1 tag, as taggers leave them
    private static let apeThenID3v1: Data = {
        let little = { (value: UInt32) in Array(MP4Writer.u32(value).reversed()) }
        let item = little(5) + little(0) + Array("Title".utf8) + [0] + Array("Lily!".utf8)
        let frame = { (flags: UInt32) in
            Array("APETAGEX".utf8) + little(2_000) + little(UInt32(item.count + 32)) + little(1) + little(flags) + [UInt8](repeating: 0, count: 8)
        }
        return Data(frame(0xA000_0000) + item + frame(0x8000_0000)) + id3v1
    }()

    /// After AudioToolbox's own last frame, which ends where STREAMINFO's count does
    @Test func readsAFileEndingInTags() throws {
        let (plain, left) = try Fixtures.flac(frames: 30_000, bits: 16, rate: 44_100)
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

    /// AudioToolbox's decoder opens only 192 to 32,768 frames a packet, so smaller and varying blocks are described
    /// by the largest that opens
    @Test(arguments: [1, 2], [4_096...4_096, 1_152...1_152, 192...192, 64...64, 16...16, 32_768...32_768, 64...4_096, 16...32_768])
    func opensADecoder(channels: Int, blockSizes: ClosedRange<Int>) throws {
        let file = FLACWriter.stream([], blockSizes: blockSizes, total: 0, channels: channels)
        let format = try #require(try Fixtures.parse(file, piece: file.count).format)
        #expect(format.description.mFramesPerPacket == UInt32(max(blockSizes.upperBound, 192)))
        _ = try PacketDecoder(source: format, file: .nullDevice)
    }

    /// Files from servers and the user's own may be anything, so every cut and flipped byte must fail cleanly
    @Test func failsCleanlyOnHostileInput() throws {
        let (file, _) = try Fixtures.flac(frames: 5_000, bits: 16, rate: 44_100)
        // Each of the first bytes, STREAMINFO among them, then enough of the rest to stay quick
        let head = min(file.count, 96)
        for place in Array(0..<head) + Array(stride(from: head, to: file.count, by: max(file.count / 32, 1))) {
            survives(file.prefix(place))
            var flipped = file
            flipped[place] ^= 0xFF
            survives(flipped)
        }
        // Long runs of sync bytes and zeros past where reading resumes, after the last frame and within a damaged
        // one, each read in time in proportion to its length
        var damaged = file
        damaged[file.count / 2] ^= 0x55
        for (input, byte) in [(file, UInt8(0xFF)), (file, 0), (damaged.prefix(file.count / 2 + 100), 0xFF), (damaged.prefix(file.count / 2 + 100), 0)] {
            // Thread CPU time, short and long in turn, the quickest of three each as other tests share the machine
            let time = { (count: Int) -> UInt64 in
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                survives(input + Data(repeating: byte, count: count))
                return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
            }
            var (short, long) = (UInt64.max, UInt64.max)
            for _ in 0..<3 {
                (short, long) = (min(short, time(100_000)), min(long, time(400_000)))
            }
            #expect(long < short * 8, "runs of \(byte) took \(short) and \(long) ns")
        }
    }

    /// Reading and decoding `file` works or throws AudioFailure, the reader never holding back more than a header
    private func survives(_ file: Data) {
        do {
            let source = try file.withUnsafeBytes { try PacketSources.make(sniffing: $0) }
            var held = 0
            for start in stride(from: 0, to: file.count, by: 7) {
                try file[start..<min(start + 7, file.count)].withUnsafeBytes { try source.parse($0) }
                held = max(held, (source as? FLACDemuxer)?.carry.count ?? 0)
            }
            #expect(held < FLAC.maxFrameHeaderLength)
            if source.format != nil {
                _ = try DecodableFile(file).decode()
            }
        } catch {
            #expect(error is AudioFailure, "\(error)")
        }
    }

    @Test func playsAHighRateFLACThroughTheMixerToItsEnd() async throws {
        let (file, _) = try Fixtures.flac(frames: 96_000, bits: 24, rate: 192_000)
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
