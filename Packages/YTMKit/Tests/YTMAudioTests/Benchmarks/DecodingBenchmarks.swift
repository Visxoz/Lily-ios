import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

/// Use YTM_BENCH=1 and a serial release build. Encoding and fixture writes are outside the timed loops.
@Suite(.serialized) struct DecodingBenchmarks {
    private func parse(_ name: String, _ data: Data, piece: Int = 65_536, batch: Int = 4) throws {
        let whole = try Fixtures.parse(data, piece: data.count)
        let expected = whole.packets
        try #require(expected.count > 0)
        let split = try Fixtures.parse(data, piece: piece)
        #expect(Fixtures.entries(split) == Fixtures.entries(whole))
        #expect(split.trailingFrames == whole.trailingFrames)
        try AudioBench.run("demux_" + name, warmup: 3, batch: batch, realtimeBlock: false) {
            let source = try Fixtures.parse(data, piece: piece)
            let packets = source.packets
            guard packets.count == expected.count, packets.frames == expected.frames else { throw AudioFailure.damaged }
            return Float(packets.frames - source.trailingFrames + Int64(packets[packets.count - 1].offset))
        }
    }

    @Test func webM() throws {
        // A two-byte element size and a single 20 ms packet per SimpleBlock.
        let count = AudioBench.full ? 10_000 : 100
        let head = Array("OpusHead".utf8) + [1, 2, 56, 1, 128, 187, 0, 0, 0, 0, 0]
        let entry = EBMLWriter.uint(EBML.trackNumber, 1) + EBMLWriter.element(EBML.codecID, Array("A_OPUS".utf8))
            + EBMLWriter.element(EBML.codecPrivate, head)
        var file = Data(EBMLWriter.element(0x1A45_DFA3, []) + EBMLWriter.unknown(EBML.segment))
        file += EBMLWriter.element(EBML.tracks, EBMLWriter.element(EBML.trackEntry, entry))
        let block = [UInt8(0xA3), 0x41, 0x30, 0x81, 0, 0, 0x80, 0xFC] + Array(repeating: 1, count: 299)
        for _ in 0..<(count / 100) {
            file += EBMLWriter.unknown(EBML.cluster)
            for _ in 0..<100 { file += block }
        }
        try parse("webm", file)
        try parse("webm_split", file, piece: 257, batch: 2)
    }

    @Test func mp4() throws {
        let audio = try Fixtures.encode(Fixtures.signal(frames: 8_192), format: kAudioFormatMPEG4AAC, rate: 44_100)
        let entry = MP4Writer.entry(Array(try #require(audio.cookie)), rate: 44_100)
        let count = AudioBench.full ? 16_384 : 256
        let packets = (0..<count).map { audio.packets[$0 % audio.packets.count] }
        let track = MP4Writer.track(entry, scale: 44_100, duration: UInt32(count * 1_024))
        var fragments = Data(MP4Writer.movie(scale: 44_100, MP4Writer.box("mvex", []) + track))
        for first in stride(from: 0, to: count, by: 128) {
            fragments += MP4Writer.fragment(Array(packets[first..<first + 128]))
        }
        try parse("mp4_fragmented", fragments, batch: 10)
        try parse("mp4_plain", MP4Writer.plain(packets, entry: entry, layout: .init(chunks: [32])), batch: 10)
        try parse("mp4_scaled", MP4Writer.plain(packets, entry: entry, layout: .init(chunks: [32], wide: true, scale: 48_000)), batch: 10)
    }

    @Test func flac() throws {
        let count = AudioBench.full ? 384_000 : 8_192
        let file = try Fixtures.lossless(frames: count, bits: 24, rate: 48_000).file
        try parse("flac_24bit", file, batch: 2)
        let short = try Fixtures.lossless(frames: 8_192, bits: 16, rate: 44_100).file
        try parse("flac_padded", short + Data(count: 65_536), batch: 2)

        // Measure the combined cost as well as the parser alone. Repeat a complete local file scan
        // through AudioToolbox using the same on-disk bytes for both the index and the decoder.
        try Fixtures.onDisk(file, named: "Track.flac") { url in
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try AudioBench.run("scan_decode_flac_24bit", warmup: 3, batch: 1, realtimeBlock: false) {
                let source = try Fixtures.parse(Data(contentsOf: url), piece: 65_536)
                guard let format = source.format else { throw AudioFailure.damaged }
                let state = PacketDecoder.SourceState(
                    packets: source.packets, available: Int64(file.count), complete: true, trailingFrames: source.trailingFrames
                )
                return try decode(format, handle, state, count: count)
            }
        }
    }

    @Test func lookup() throws {
        for variable in [false, true] {
            var packets = PacketIndex(firstFrame: 100)
            let count = AudioBench.full ? 65_536 : 512
            for index in 0..<count {
                try packets.append(offset: Int64(index * 301), size: 300, frames: variable ? 480 * (index % 3 + 1) : 960)
            }
            let probes = (0..<4_096).map { packets.firstFrame + Int64($0 * 104_729) % packets.frames }
            try AudioBench.run(variable ? "seek_variable" : "seek_uniform", warmup: 3, batch: 8, realtimeBlock: false) {
                var sum = 0
                for frame in probes {
                    guard let found = packets.packet(holding: frame) else { throw AudioFailure.damaged }
                    sum &+= found.index &+ Int(packets.start(of: found.index))
                }
                return Float(sum & 0xFFFF)
            }
        }
    }

    @Test func fileTags() throws {
        let comments = FLACWriter.comments(["TITLE=Lily", "ARTIST=One", "ARTIST=Two", "ALBUM=Album", "REPLAYGAIN_TRACK_GAIN=-3.4 dB"])
        let cover = [UInt8(0xFF), 0xD8, 0xFF, 0xE0] + Array(repeating: 0, count: AudioBench.full ? 1 << 20 : 128)
        let flac = FLACWriter.stream([], blockSizes: 4_096...4_096, total: 441_000, blocks: [(4, comments), (6, FLACWriter.picture(cover))])
        let layout = MP4Writer.Layout(items: [MP4Writer.item(MP4.title, Array("Lily".utf8)), MP4Writer.item(MP4.covr, cover, type: 13)])
        let mp4 = try Fixtures.plainAAC(Fixtures.signal(frames: 8_192), layout: layout).file
        for (name, data) in [("flac", flac), ("mp4", mp4)] {
            try Fixtures.onDisk(data, named: "Track") { url in
                let original = try FileTags(reading: url)
                try #require(original.title == "Lily")
                try AudioBench.run("tags_" + name, warmup: 3, batch: 16, realtimeBlock: false) {
                    let tags = try FileTags(reading: url)
                    guard tags == original else { throw AudioFailure.damaged }
                    return Float(tags.title.utf8.count) + Float(tags.seconds ?? 0)
                }
            }
        }
    }

    @Test func decode() throws {
        let count = AudioBench.full ? 96_000 : 8_192
        let samples = Fixtures.signal(frames: count)
        let files = [
            ("opus", try Fixtures.opusWebM(samples)),
            ("aac", try Fixtures.aacMP4(samples, edited: true)),
            ("flac", try Fixtures.lossless(frames: count, bits: 24, rate: 48_000).file),
            ("alac", try Fixtures.lossless(frames: count, bits: 24, rate: 48_000, format: kAudioFormatAppleLossless).file),
        ]
        for (name, data) in files {
            let file = try DecodableFile(data)
            let format = try #require(file.source.format)
            try AudioBench.run("decode_" + name, warmup: 3, batch: 3, realtimeBlock: false) {
                try decode(format, file.file, file.state, count: count)
            }
        }
    }

    private func decode(_ format: SourceFormat, _ file: FileHandle, _ state: PacketDecoder.SourceState, count: Int) throws -> Float {
        let decoder = try PacketDecoder(source: format, file: file)
        var decoded = 0
        var sum: Float = 0
        while case .frames(let frames) = try decoder.supply(state) {
            sum += decoder.samples(0)[frames / 2]
            decoded += frames
            decoder.consume(frames)
        }
        guard decoded == count else { throw AudioFailure.damaged }
        return sum
    }
}
