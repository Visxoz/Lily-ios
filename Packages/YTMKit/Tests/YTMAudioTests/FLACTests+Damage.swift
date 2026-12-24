import Foundation
import Testing
@testable import YTMAudio

extension FLACTests {
    /// Each possible incoming CRC includes the one that ends the frame at each byte in the word.
    @Test func wordScanPreservesEveryPossibleFrameBoundary() {
        let word: UInt64 = 0x0182_037F_ABCD_10EE
        let bytes = MP4Writer.u64(word)
        FLAC.crc16Table.withUnsafeBufferPointer { table in
            var checked = 0
            for initial in UInt16.min...UInt16.max {
                var crc = initial
                var intermediateZero = false
                for (i, byte) in bytes.enumerated() {
                    crc = FLAC.crc16(crc, byte, table)
                    if crc == 0, i < 7 { intermediateZero = true }
                }
                if let fast = FLAC.advance(initial, over: word, table) {
                    guard !intermediateZero, fast == crc else {
                        Issue.record("Missed a boundary or changed the CRC starting at \(initial)")
                        return
                    }
                    checked += 1
                }
            }
            #expect(checked > 65_000)
            for shift in stride(from: 0, to: 64, by: 8) {
                #expect(FLAC.advance(0x3210, over: word | (UInt64(0xFF) << shift), table) == nil)
            }
        }
    }

    @Test func zeroPaddingKeepsTheSameLastPacketAtEveryAlignment() throws {
        let frame = FLACWriter.frame(distinctBlocks(1)[0], number: 0)
        let file = FLACWriter.stream([frame], blockSizes: 64...256, total: 64)
        for padding in [7, 8, 9, 15, 16, 17, 101, 512, 1_024] {
            let data = file + Data(count: padding) + Self.id3v1
            let expected = try Fixtures.entries(Fixtures.parse(data, piece: 1))
            for piece in [8, 9, 13, 17, 83, data.count] {
                #expect(try Fixtures.entries(Fixtures.parse(data, piece: piece)) == expected, "padding \(padding), piece \(piece)")
            }
        }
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

    /// A corrupt sample byte costs its own frame alone, the next found within it, or with that one corrupt too the frames
    /// starting within a verbatim frame's length, a chance header past it leaving its rate to STREAMINFO passed over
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

    /// A damaged header costs its own frame alone, the one before ending where a sync code follows its CRC zero with
    /// STREAMINFO's longest frame unknown, or a header damaged only in its sync code, or in both so no header shows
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

    /// A cut file plays and reports the frames before the cut, its last left out though listed at a chance CRC zero, kept if cut at
    /// its end or in the next header, after a damaged last header or sync code, or from a longer file keeping its STREAMINFO, tagged or not, a whole file keeping STREAMINFO's length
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
        let (plain, left) = try Fixtures.lossless(frames: 60_000, bits: 16, rate: 44_100)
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

    // Explicit type keeps @Test macro expansion from triggering exponential tuple-literal type-checking.
    private static let decodeFailureCases: [(Int, [Int], [Int])] = [
        (64, [3, 100, 150], [3, 100, 150]), (64, [3, 132], [3, 132]), (64, [3, 4], Array(3..<68)),
        (1_152, [7], [7]), (1_152, [8], [8]), (1_152, [2, 15], [2, 15]),
    ]

    /// A frame whose CRC checks but which the decoder fails costs that frame alone, not the rest of its batch, whether later in the call
    /// after the restart, in a later batch or first in a call, while a failure straight after one costs the rest of the batch, and blocks of 1,152 straddle the decoder's 8,192 frames of output
    @Test(arguments: decodeFailureCases)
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

    /// Files from servers and the user's own may be anything, so every cut and flipped byte must fail cleanly
    @Test func failsCleanlyOnHostileInput() throws {
        let (file, _) = try Fixtures.lossless(frames: 5_000, bits: 16, rate: 44_100)
        // Reuse one scratch file across hostile inputs to avoid hundreds of temp-file create/unlink cycles.
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        // Each of the first bytes, STREAMINFO among them, then enough of the rest to stay quick
        let head = min(file.count, 96)
        for place in Array(0..<head) + Array(stride(from: head, to: file.count, by: max(file.count / 32, 1))) {
            survives(file.prefix(place), scratch: scratch)
            var flipped = file
            flipped[place] ^= 0xFF
            survives(flipped, scratch: scratch)
        }
        // Long runs of sync bytes and zeros past where reading resumes, after the last frame and within a damaged
        // one, each read in time in proportion to its length
        var damaged = file
        damaged[file.count / 2] ^= 0x55
        for (input, byte) in [(file, UInt8(0xFF)), (file, 0), (damaged.prefix(file.count / 2 + 100), 0xFF), (damaged.prefix(file.count / 2 + 100), 0)] {
            // Pre-build both payloads outside the timing loop so only parsing and decoding are measured.
            let shortInput = input + Data(repeating: byte, count: 100_000)
            let longInput = input + Data(repeating: byte, count: 400_000)
            // Thread CPU time, short and long in turn, the quickest of three each as other tests share the machine
            let time = { (data: Data) -> UInt64 in
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                survives(data, scratch: scratch)
                return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
            }
            var (short, long) = (UInt64.max, UInt64.max)
            for _ in 0..<3 {
                (short, long) = (min(short, time(shortInput)), min(long, time(longInput)))
            }
            #expect(long < short * 8, "runs of \(byte) took \(short) and \(long) ns")
        }
    }

    /// Random damage read in pieces of random sizes, from the seek table's points too, where a test build stops on any
    /// read outside the bytes given
    @Test func survivesRandomDamage() throws {
        let (plain, _) = try Fixtures.lossless(frames: 20_000, bits: 16, rate: 44_100)
        let original = try Fixtures.parse(plain, piece: plain.count)
        let audioStart = Int(try #require(original.packets.entries.first).offset)
        let table = [0, 1, 2].flatMap {
            MP4Writer.u64(UInt64(original.packets.start(of: $0))) + MP4Writer.u64(UInt64(Int(original.packets[$0].offset) - audioStart))
                + MP4Writer.u16(4_096)
        }
        let file = FLACWriter.rewrapped(plain, audioStart: audioStart, blocks: [(3, table)], tag: 10)
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        var random = Seeded(state: 1)
        for _ in 0..<300 {
            var damaged = file
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                // Half in the metadata, which is a sliver of the file
                let place = Int.random(in: 0..<(Bool.random(using: &random) ? 160 : damaged.count), using: &random)
                // Sync bytes and zeros are what a frame's end is told by
                damaged[place] = [0xFF, 0xF8, 0, UInt8.random(in: .min ... .max, using: &random)].randomElement(using: &random) ?? 0
            }
            survives(damaged, scratch: scratch, piece: Int.random(in: 1...4_096, using: &random), resuming: true)
        }
    }

    /// Repeats run to run, so a failure can be found again
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ mixed >> 30) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ mixed >> 27) &* 0x94D0_49BB_1331_11EB
            return mixed ^ mixed >> 31
        }
    }

    /// Reading and decoding `file` works or throws AudioFailure, the reader never holding back more than a header;
    /// `resuming` also reads on from each seek point, as a seek does
    private func survives(_ file: Data, scratch: URL, piece: Int = 7, resuming: Bool = false) {
        do {
            var held = 0
            let source = try file.withUnsafeBytes { bytes in
                let source = try PacketSources.make(sniffing: bytes)
                // One cast rather than one per piece
                let flac = source as? FLACDemuxer
                for start in stride(from: 0, to: bytes.count, by: piece) {
                    try source.parse(UnsafeRawBufferPointer(rebasing: bytes[start..<min(start + piece, bytes.count)]))
                    if let flac {
                        held = max(held, flac.carry.count)
                    }
                }
                for point in source.seekPoints where resuming && point.offset < bytes.count {
                    try? source.resumed(at: point).parse(UnsafeRawBufferPointer(rebasing: bytes[Int(point.offset)...]))
                }
                return source
            }
            #expect(held < FLAC.maxFrameHeaderLength)
            if source.format != nil {
                let decodable = try DecodableFile(file, at: scratch)
                defer { try? decodable.file.close() }
                _ = try decodable.decode()
            }
        } catch {
            #expect(error is AudioFailure, "\(error)")
        }
    }
}
