import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

/// A plain file's packets listed from its sample tables, as the user's own `.m4a` files come
struct PlainMP4Tests {
    private let samples = Fixtures.signal(frames: 20_000, silence: 1_000)

    /// The music's length in frames, as playback cuts it
    private func length(_ source: any PacketSource) throws -> Int64 {
        source.packets.frames - (try #require(source.format)).leadingFrames - source.trailingFrames
    }

    /// `data` with `bytes` written `at` bytes past the type of its first `box`
    private func patched(_ data: Data, box: String, at offset: Int, _ bytes: [UInt8]) throws -> Data {
        let type = try #require(data.firstRange(of: Data(box.utf8)))
        var data = data
        data.replaceSubrange(type.upperBound + offset..<type.upperBound + offset + bytes.count, with: bytes)
        return data
    }

    @Test func readsAnM4AAsAudioToolboxDoes() throws {
        let data = try Fixtures.m4a(samples)
        let source = try Fixtures.parse(data, piece: data.count)
        let format = try #require(source.format)
        #expect(format.description.mFormatID == kAudioFormatMPEG4AAC && format.sampleRate == 44_100)
        #expect(format.leadingFrames == MP4Demuxer.defaultPriming)
        #expect(try length(source) == Int64(samples.count), "the gapless note gives the length")
        let listed = try Fixtures.withAudioToolbox(data, as: kAudioFileM4AType) { try Fixtures.audioToolboxPackets(from: $0, byteCount: data.count) }
        #expect(listed == Fixtures.entries(source).map { Array($0.prefix(2)) })
        for piece in [1, 7, 4_096] {
            #expect(try Fixtures.entries(Fixtures.parse(data, piece: piece)) == Fixtures.entries(source), "pieces of \(piece) bytes")
        }
        let decoded = try DecodableFile(data).decode()
        #expect(decoded.count == samples.count && bestLag(samples[2_000..<3_000], in: decoded, at: 2_000) == 0)
    }

    /// Its richer layer at the full rate, gapless from Apple's note, which counts the core's frames at half that
    @Test func decodesHEAAC() throws {
        let data = try Fixtures.m4a(samples, format: kAudioFormatMPEG4AAC_HE)
        let format = try #require(Fixtures.parse(data, piece: data.count).format)
        #expect(format.description.mFormatID == kAudioFormatMPEG4AAC_HE && format.sampleRate == 44_100)
        let decoded = try DecodableFile(data).decode()
        #expect(decoded.count == samples.count && bestLag(samples[2_000..<3_000], in: decoded, at: 2_000, search: 3_000) == 0)
    }

    @Test func listsEveryLayoutAlike() throws {
        let layouts: [MP4Writer.Layout] = [
            .init(), .init(moovLast: true), .init(wide: true), .init(gap: 5), .init(otherTrack: true), .init(chunks: [1]),
            .init(chunks: [5, 4, 4, 7]), .init(versionedMeta: false),
        ]
        for layout in layouts {
            let (data, packets) = try Fixtures.plainAAC(samples, layout: layout)
            let source = try Fixtures.parse(data, piece: 7)
            #expect(source.packets.count == packets.count && source.seekPoints.isEmpty, "\(layout)")
            for (entry, packet) in zip(source.packets.entries, packets) {
                #expect(Array(data[Int(entry.offset)..<Int(entry.offset) + Int(entry.size)]) == packet && entry.frames == 1_024, "\(layout)")
            }
            #expect(try length(source) == Int64(samples.count), "\(layout)")
            #expect(try Fixtures.entries(Fixtures.parse(data, piece: 1)) == Fixtures.entries(source), "\(layout)")
        }
    }

    @Test func decodesAndSeeksGaplessly() throws {
        let file = try DecodableFile(Fixtures.plainAAC(samples, layout: .init(gap: 3)).file)
        let whole = try file.decode()
        #expect(whole.count == samples.count && bestLag(samples[2_000..<3_000], in: whole, at: 2_000) == 0)
        for target in [1, 4_095, 12_345, 19_000] {
            let part = try file.decode(from: Int64(target), limit: 1_000)
            #expect(part.count == min(1_000, samples.count - target) && largestError(part, whole[target...]) < 1e-5, "seek to \(target)")
        }
    }

    @Test(arguments: [false, true])
    func playsThroughTheMixerToItsEnd(moovLast: Bool) async throws {
        let file = try moovLast ? Fixtures.plainAAC(samples, layout: .init(moovLast: true)).file : Fixtures.m4a(samples)
        let playback = OfflinePlayback(files: ["one": file])
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.render(seconds: 1)
        // The music ends 21,769 frames into the output's 48 kHz
        #expect(output[2_000..<21_000].contains { abs($0) > 0.1 })
        #expect(output[22_500...].allSatisfy { abs($0) < 1e-4 })
        #expect(playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .finished])
    }

    @Test func theEditListComesFirstThenTheGaplessNoteThenTheDefault() throws {
        let plain = try Fixtures.parse(Fixtures.plainAAC(samples, noted: false).file, piece: 333)
        #expect(try #require(plain.format).leadingFrames == MP4Demuxer.defaultPriming && plain.trailingFrames == 0)
        let note = MP4Writer.gapless(priming: 1_000, frames: 15_000, padding: 0)
        let noted = try Fixtures.parse(Fixtures.plainAAC(samples, noted: false, layout: .init(items: [note])).file, piece: 333)
        #expect(try #require(noted.format).leadingFrames == 1_000 && length(noted) == 15_000)
        let edits = MP4Writer.edit(length: UInt64(samples.count), start: 2_112)
        let edited = try Fixtures.parse(Fixtures.plainAAC(samples, noted: false, layout: .init(edits: edits, items: [note])).file, piece: 333)
        #expect(try #require(edited.format).leadingFrames == 2_112 && length(edited) == Int64(samples.count))
    }

    @Test func aBadGaplessNoteIsPassedOver() throws {
        let past = String(Int(44_100 * SourceFormat.longestSeconds) + 1, radix: 16)
        let notes = [
            "", " 00000000 00000840 00000000", " 00000000 ZZ 00000000 0000000000004E20",
            " 00000000 00000840 00000000 0000000000000000", " 00000000 \(past) 00000000 0000000000004E20",
            " 00000000 00000840 00000000 \(past)",
        ]
        for note in notes {
            let file = try Fixtures.plainAAC(samples, noted: false, layout: .init(items: [MP4Writer.freeform("iTunSMPB", note)])).file
            let source = try Fixtures.parse(file, piece: 333)
            #expect(try #require(source.format).leadingFrames == MP4Demuxer.defaultPriming && source.trailingFrames == 0, "\(note)")
        }
    }

    @Test func countsFramesFromTheTimeSoFar() throws {
        // Half the rate as HE-AAC's core has it, then ticks no packet fills exactly, which would drift if each were rounded alone
        for (scale, sizes) in [(22_050, 1_024...1_024), (48_000, 1_023...1_024)] {
            let (data, packets) = try Fixtures.plainAAC(samples, layout: .init(scale: scale))
            let source = try Fixtures.parse(data, piece: 333)
            let ticks = Double(packets.count * (scale * 1_024 / 44_100))
            #expect(source.packets.count == packets.count && source.packets.entries.allSatisfy { sizes.contains(Int($0.frames)) }, "\(scale)")
            #expect(source.packets.frames == Int64((ticks * 44_100 / Double(scale)).rounded()), "\(scale)")
        }
    }

    @Test func aShortLastDeltaShortensTheLastPacket() throws {
        let source = try Fixtures.parse(Fixtures.plainAAC(samples, noted: false, layout: .init(lastDelta: 100)).file, piece: 333)
        #expect(source.packets.entries.last?.frames == 100 && source.packets.entries.dropLast().allSatisfy { $0.frames == 1_024 })
    }

    @Test func aUniformSizeListsEverySample() throws {
        let (data, packets) = try Fixtures.plainAAC(samples, layout: .init(uniform: true))
        let source = try Fixtures.parse(data, piece: data.count)
        #expect(source.packets.count == packets.count && source.packets.entries.allSatisfy { Int($0.size) == packets[0].count })
    }

    @Test func ignoresAnUnusedChunkRunAfterTheLastChunk() throws {
        let (file, packets) = try Fixtures.plainAAC(samples, layout: .init(chunks: [1, .max]))
        let oneChunk = try patched(file, box: "stco", at: 4, MP4Writer.u32(1))
        let data = try patched(oneChunk, box: "stsc", at: 12, MP4Writer.u32(UInt32(packets.count)))
        #expect(try Fixtures.entries(Fixtures.parse(data, piece: 333)) == Fixtures.entries(Fixtures.parse(file, piece: 333)))
    }

    @Test func refusesTablesThatDontAgree() throws {
        let data = try Fixtures.plainAAC(samples).file
        let wide = try Fixtures.plainAAC(samples, layout: .init(wide: true, uniform: true)).file
        let refused: [(Data, AudioFailure)] = [
            // Another sample description, a first run past the first chunk, a sample more than the chunks hold
            (try patched(data, box: "stsc", at: 16, [0, 0, 0, 2]), .unsupported),
            (try patched(data, box: "stsc", at: 8, [0, 0, 0, 2]), .damaged),
            (try patched(data, box: "stsz", at: 8, MP4Writer.u32(UInt32(data.count))), .damaged),
            // A packet of no frames, times for fewer samples than there are
            (try patched(data, box: "stts", at: 12, [0, 0, 0, 0]), .damaged),
            (try patched(data, box: "stts", at: 8, [0, 0, 0, 1]), .damaged),
            // More uniform samples than a day holds, an offset past 4 GB
            (try patched(wide, box: "stsz", at: 8, [0xFF, 0xFF, 0xFF, 0xFF]), .damaged),
            (try patched(wide, box: "co64", at: 8, MP4Writer.u64(1 << 32)), .unsupported),
        ]
        for (file, failure) in refused {
            #expect(throws: failure) { try Fixtures.parse(file, piece: file.count) }
        }
    }

    @Test func survivesAnyByteOfItsMovieOverwritten() throws {
        let data = try Fixtures.plainAAC(Fixtures.signal(frames: 4_096), layout: .init(items: [MP4Writer.item(MP4.title, Array("Title".utf8))])).file
        let movie = try #require(data.firstRange(of: Data("moov".utf8)))
        var file = data
        for index in movie.lowerBound..<file.count {
            let original = file[index]
            file[index] = 0xFF
            do {
                _ = try Fixtures.parse(file, piece: 64)
            } catch {
                #expect(error is AudioFailure)
            }
            file[index] = original
        }
    }
}
