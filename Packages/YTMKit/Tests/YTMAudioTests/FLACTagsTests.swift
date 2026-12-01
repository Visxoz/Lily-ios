import Foundation
import Testing
@testable import YTMAudio

struct FLACTagsTests {
    /// Ten seconds at 44.1 kHz, its frames never read
    private func file(_ blocks: [(type: UInt8, body: [UInt8])], channels: Int = 1) -> Data {
        FLACWriter.stream([], blockSizes: 4_096...4_096, total: 441_000, channels: channels, blocks: blocks)
    }

    /// `data` as `name`.flac
    private func read(_ data: Data, name: String = "Song") throws -> FLACTags {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: name + ".flac")
        try data.write(to: url)
        return try FLACTags(reading: url)
    }

    @Test func readsEachFieldPastAPicture() throws {
        let comments = FLACWriter.comments(["TITLE=Title", "ARTIST=Artist", "ALBUM=Album", "REPLAYGAIN_TRACK_GAIN=-7.89 dB", "GENRE=Pop"])
        let data = file([(6, [UInt8](repeating: 0xFF, count: 5_000)), (4, comments), (1, [UInt8](repeating: 0, count: 100))])
        let expected = FLACTags(title: "Title", artist: "Artist", album: "Album", seconds: 10, bytes: Int64(data.count), gain: -7.89)
        #expect(try read(data) == expected)
    }

    @Test func namesAreAnyCaseAndEveryArtistJoins() throws {
        let tags = try read(file([(4, FLACWriter.comments(["title=Title", "Artist=One", "aRtIsT=Two", "replaygain_track_gain=+2.5"]))]))
        #expect(tags.title == "Title" && tags.artist == "One, Two" && tags.gain == 2.5)
    }

    @Test func withoutATitleTheFileNameStandsIn() throws {
        let untagged = try read(file([(1, [0, 0])]), name: "Some Artist - Some Title")
        #expect(untagged.title == "Some Title" && untagged.artist == "Some Artist" && untagged.album == nil)
        let tagged = try read(file([(4, FLACWriter.comments(["ARTIST=Tagged"]))]), name: "Named - Title")
        #expect(tagged.title == "Title" && tagged.artist == "Tagged")
    }

    @Test func theFileNameSplitsOnItsFirstDash() {
        let cases: [(name: String, title: String, artist: String?)] = [
            ("A - B - C", "B - C", "A"), ("Title", "Title", nil), (" - Title", " - Title", nil), ("Artist-Title", "Artist-Title", nil),
        ]
        for (name, title, artist) in cases {
            let named = FLACTags.named(name)
            #expect(named.title == title && named.artist == artist, "\(name)")
        }
    }

    @Test func replayGainWithOrWithoutItsUnit() {
        #expect(FLACTags.gain("-7.89 dB") == -7.89)
        #expect(FLACTags.gain("+3.20 DB") == 3.2)
        #expect(FLACTags.gain("1.5") == 1.5)
        for junk in ["nan", "inf", "1e300", "loud", ""] {
            #expect(FLACTags.gain(junk) == nil, "\(junk)")
        }
    }

    @Test func aCommentBlockOverTheLimitIsNoTags() throws {
        let long = "TITLE=" + String(repeating: "a", count: FLACTags.longestComments)
        let tags = try read(file([(4, FLACWriter.comments([long, "ARTIST=Artist"]))]), name: "Named")
        #expect(tags.title == "Named" && tags.artist == nil)
    }

    @Test func hostileCommentsAreNoTags() throws {
        var past = FLACWriter.comments(["TITLE=Title"])
        // The comment's length, after the vendor's and the count
        past.replaceSubrange(12..<16, with: [0xFF, 0xFF, 0xFF, 0x7F])
        for body in [past, FLACWriter.comments(["TITLE=Title"], count: Int(UInt32.max)), [1, 2, 3]] {
            #expect(try read(file([(4, body)]), name: "Named").title == "Named")
        }
    }

    @Test func endlessPaddingEndsTheWalk() throws {
        let padding = Array(repeating: (type: UInt8(1), body: [UInt8]()), count: FLACTags.maxBlocks)
        #expect(try read(file(padding + [(4, FLACWriter.comments(["TITLE=Title"]))]), name: "Named").title == "Named")
    }

    @Test func readsPastAnID3v2Tag() throws {
        let plain = file([])
        let tagged = FLACWriter.rewrapped(plain, audioStart: plain.count, blocks: [(4, FLACWriter.comments(["TITLE=Title"]))], tag: 300)
        #expect(try read(tagged).title == "Title")
    }

    @Test func aFileTheEngineWouldRefuseIsKnown() {
        #expect(throws: AudioFailure.unsupported) { try read(file([], channels: 3)) }
        #expect(throws: AudioFailure.unsupported) { try read(Data("OggS and the rest".utf8)) }
        #expect(throws: AudioFailure.damaged) { try read(file([(0x7F, [])])) }
    }

    @Test func aHeadCutAnywhereFailsCleanly() throws {
        let whole = file([(6, [1, 2, 3]), (4, FLACWriter.comments(["TITLE=Title", "ARTIST=Artist"]))])
        let tagged = FLACWriter.rewrapped(whole, audioStart: whole.count, blocks: [(4, FLACWriter.comments(["TITLE=Title"]))], tag: 16)
        for data in [whole, tagged] {
            for length in 0..<data.count {
                do {
                    _ = try read(data.prefix(length))
                } catch {
                    #expect(error is AudioFailure, "cut at \(length)")
                }
            }
        }
    }
}
