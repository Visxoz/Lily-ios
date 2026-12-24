import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

struct FLACTagsTests {
    /// Ten seconds at 44.1 kHz, its frames never read
    private func file(_ blocks: [(type: UInt8, body: [UInt8])], channels: Int = 1) -> Data {
        FLACWriter.stream([], blockSizes: 4_096...4_096, total: 441_000, channels: channels, blocks: blocks)
    }

    private func read(_ data: Data, name: String = "Song") throws -> FileTags {
        try Fixtures.onDisk(data, named: name + ".flac") { try FileTags(reading: $0) }
    }

    private func picture(_ data: Data) throws -> Data? {
        try Fixtures.onDisk(data, named: "Song.flac") { FileTags.picture(reading: $0) }
    }

    private let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]
    private let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 4, 5]

    @Test func thePictureIsTheFrontCoverElseTheFirst() throws {
        let back = FLACWriter.picture(png, kind: 4)
        let comments = FLACWriter.comments(["TITLE=Title"])
        let cover = try picture(file([(6, back), (4, comments), (6, FLACWriter.picture(jpeg))]))
        #expect(cover?.startIndex == 0 && cover == Data(jpeg))
        #expect(try picture(file([(6, back), (6, FLACWriter.picture(jpeg, kind: 5))])) == Data(png))
        #expect(try picture(file([(4, comments)])) == nil)
    }

    @Test func onlyAJPEGOrPNGIsTaken() throws {
        let gif = FLACWriter.picture(Array("GIF89a".utf8))
        let url = FLACWriter.picture(Array("-->https://example.com/a.jpg".utf8))
        #expect(try picture(file([(6, gif), (6, url), (6, FLACWriter.picture(png, kind: 0))])) == Data(png))
        #expect(try picture(file([(6, gif)])) == nil)
    }

    @Test func aPictureOverTheBoundIsPassedOver() throws {
        let large = jpeg + [UInt8](repeating: 0, count: Int(FileTags.largestPicture) - jpeg.count + 1)
        #expect(try picture(file([(6, FLACWriter.picture(large)), (6, FLACWriter.picture(png, kind: 4))])) == Data(png))
        let largest = Array(large.dropLast())
        #expect(try picture(file([(6, FLACWriter.picture(largest))])) == Data(largest))
    }

    @Test func aPictureWhoseLengthsDontHoldIsPassedOver() throws {
        var past = FLACWriter.picture(jpeg)
        // The image's length, after the kind, the MIME type, the description and the size
        past.replaceSubrange(38..<42, with: [0x00, 0x00, 0x10, 0x00])
        var described = FLACWriter.picture(jpeg)
        described.replaceSubrange(18..<22, with: [0xFF, 0xFF, 0xFF, 0x7F])
        var short = FLACWriter.picture(jpeg)
        short[41] = 2 // The JPEG signature ends past the declared length.
        #expect(try picture(file([(6, past), (6, described), (6, short), (6, FLACWriter.picture(png, kind: 4))])) == Data(png))
        #expect(try picture(file([(6, FLACWriter.picture(Array(jpeg.prefix(3))))])) == nil)
    }

    @Test func readsEachFieldPastAPicture() throws {
        let comments = FLACWriter.comments(["TITLE=Title", "ARTIST=Artist", "ALBUM=Album", "REPLAYGAIN_TRACK_GAIN=-7.89 dB", "GENRE=Pop"])
        let data = file([(6, [UInt8](repeating: 0xFF, count: 5_000)), (4, comments), (1, [UInt8](repeating: 0, count: 100))])
        let expected = FileTags(
            title: "Title", artist: "Artist", album: "Album", seconds: 10, bytes: Int64(data.count), gain: -7.89, format: kAudioFormatFLAC
        )
        #expect(try read(data) == expected)
    }

    @Test func namesAreAnyCaseAndEveryArtistJoins() throws {
        let tags = try read(file([(4, FLACWriter.comments(["title=Title", "Artist=One", "aRtIsT=Two", "replaygain_track_gain=+2.5"]))]))
        #expect(tags.title == "Title" && tags.artist == "One, Two" && tags.gain == 2.5)
    }

    @Test func readsEachLyricsTagInAnyCase() throws {
        let comments = FLACWriter.comments(["unsyncedlyrics=Plain", "TITLE=Title", "Lyrics=[00:01.00]Timed\n", "UNSYNCED LYRICS=Spaced"])
        let lyrics = try Fixtures.onDisk(file([(4, comments)]), named: "Song.flac") { FileTags.lyrics(reading: $0) }
        #expect(lyrics == ["[00:01.00]Timed", "Plain", "Spaced"])
        #expect(try Fixtures.onDisk(file([]), named: "Song.flac") { FileTags.lyrics(reading: $0) }.isEmpty)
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
            let named = FileTags.named(name)
            #expect(named.title == title && named.artist == artist, "\(name)")
        }
    }

    @Test func replayGainWithOrWithoutItsUnit() {
        #expect(FileTags.gain("-7.89 dB") == -7.89)
        #expect(FileTags.gain("+3.20 DB") == 3.2)
        #expect(FileTags.gain("1.5") == 1.5)
        for junk in ["nan", "inf", "1e300", "loud", ""] {
            #expect(FileTags.gain(junk) == nil, "\(junk)")
        }
    }

    @Test func aCommentBlockOverTheLimitIsNoTags() throws {
        let long = "TITLE=" + String(repeating: "a", count: FileTags.longestComments)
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
        let padding = Array(repeating: (type: UInt8(1), body: [UInt8]()), count: FileTags.maxBlocks)
        #expect(try read(file(padding + [(4, FLACWriter.comments(["TITLE=Title"]))]), name: "Named").title == "Named")
    }

    @Test func readsPastAnID3v2Tag() throws {
        let plain = file([])
        // The 10-byte ID3 header plus 4,084 bytes puts the FLAC marker across the first page.
        for size in [300, 4_084] {
            let tagged = FLACWriter.rewrapped(plain, audioStart: plain.count, blocks: [(4, FLACWriter.comments(["TITLE=Title"]))], tag: size)
            #expect(try read(tagged).title == "Title")
        }
    }

    @Test func aFileTheEngineWouldRefuseIsKnown() {
        #expect(throws: AudioFailure.unsupported) { try read(file([], channels: 3)) }
        #expect(throws: AudioFailure.unsupported) { try read(Data("OggS and the rest".utf8)) }
        #expect(throws: AudioFailure.damaged) { try read(file([(0x7F, [])])) }
    }

    @Test func aHeadCutAnywhereFailsCleanly() throws {
        let whole = file([(6, [1, 2, 3]), (4, FLACWriter.comments(["TITLE=Title", "ARTIST=Artist"]))])
        let tagged = FLACWriter.rewrapped(whole, audioStart: whole.count, blocks: [(4, FLACWriter.comments(["TITLE=Title"]))], tag: 16)
        let pictured = file([(6, FLACWriter.picture(jpeg))])
        // One file rewritten for every cut rather than a folder each
        try Fixtures.onDisk(Data(), named: "Song.flac") { url in
            for data in [whole, tagged] {
                for length in 0..<data.count {
                    try data.prefix(length).write(to: url)
                    do {
                        _ = try FileTags(reading: url)
                    } catch {
                        #expect(error is AudioFailure, "cut at \(length)")
                    }
                }
            }
            for length in 0..<pictured.count {
                try pictured.prefix(length).write(to: url)
                #expect(FileTags.picture(reading: url) == nil, "cut at \(length)")
            }
        }
    }
}
