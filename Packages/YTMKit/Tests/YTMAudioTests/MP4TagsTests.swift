import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

struct MP4TagsTests {
    private let samples = Fixtures.signal(frames: 4_096)
    private let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]
    private let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 4, 5]

    private func file(_ items: [[UInt8]] = [], itemData: [Data] = [], layout: MP4Writer.Layout = .init()) throws -> Data {
        var layout = layout
        layout.items = items
        layout.itemData = itemData
        return try Fixtures.plainAAC(samples, layout: layout).file
    }

    private func read(_ data: Data, name: String = "Song") throws -> FileTags {
        try Fixtures.onDisk(data, named: name + ".m4a") { try FileTags(reading: $0) }
    }

    private func picture(_ data: Data) throws -> Data? {
        try Fixtures.onDisk(data, named: "Song.m4a") { FileTags.picture(reading: $0) }
    }

    private func text(_ code: UInt32, _ value: String) -> [UInt8] {
        MP4Writer.item(code, Array(value.utf8))
    }

    @Test func readsEachTagAndTheLengthPlaybackGives() throws {
        let items = [
            text(MP4.title, "Title"), text(MP4.artist, "Artist"), text(MP4.album, "Album"),
            MP4Writer.freeform("replaygain_track_gain", "-7.89 dB"), text(0xA900_0000 | MP4.code("gen"), "Pop"),
        ]
        for layout in [MP4Writer.Layout(), .init(gap: 4_096, moovLast: true), .init(versionedMeta: false)] {
            let data = try file(items, layout: layout)
            let expected = FileTags(
                title: "Title", artist: "Artist", album: "Album", seconds: Double(samples.count) / 44_100, bytes: Int64(data.count),
                gain: -7.89, format: kAudioFormatMPEG4AAC
            )
            #expect(try read(data) == expected, "\(layout)")
        }
    }

    @Test func readsTheLyricsItemThenAFreeformOne() throws {
        let data = try file([MP4Writer.freeform("UNSYNCEDLYRICS", "Plain"), text(MP4.lyrics, "One\rTwo")])
        #expect(try Fixtures.onDisk(data, named: "Song.m4a") { FileTags.lyrics(reading: $0) } == ["One\rTwo", "Plain"])
    }

    @Test func withoutATitleTheFileNameStandsIn() throws {
        let tags = try read(file([]), name: "Some Artist - Some Title")
        #expect(tags.title == "Some Title" && tags.artist == "Some Artist" && tags.gain == nil)
    }

    @Test func aFreeformTitleUsesASCIICaseAndSkipsTheFilenameArtist() throws {
        let items = [MP4Writer.freeform("T\u{131}TLE", "Ignored"), MP4Writer.freeform("tItLe", " Tagged\n"), text(MP4.artist, "  ")]
        let tags = try read(file(items), name: "Artist - Title")
        #expect(tags.title == "Tagged" && tags.artist == nil)
    }

    @Test func theCoverIsTheFirstJPEGOrPNG() throws {
        let gif = MP4Writer.item(MP4.covr, Array("GIF89a".utf8), type: 12)
        #expect(try picture(file([gif, MP4Writer.item(MP4.covr, png, type: 14)])) == Data(png))
        #expect(try picture(file([text(MP4.title, "Title"), MP4Writer.item(MP4.covr, jpeg, type: 13)])) == Data(jpeg))
        #expect(try picture(file([gif])) == nil)
        // Build the oversized cover as Data so debug runs avoid multi-megabyte [UInt8] copies.
        let large = MP4Writer.itemData(MP4.covr, jpeg, zeroPadding: Int(FileTags.largestPicture) - jpeg.count + 1, type: 13)
        #expect(try picture(file(itemData: [large])) == nil, "over the bound")
    }

    @Test func refusesAFileTheEngineWontPlayWhole() throws {
        let whole = try file([text(MP4.title, "Title")])
        #expect(throws: AudioFailure.damaged) { try read(whole.dropLast()) }
        #expect(throws: AudioFailure.unsupported) { try read(Fixtures.aacMP4(samples)) }
        // A movie past playback's bound, and media data running to the end before the movie
        let cover = MP4Writer.itemData(MP4.covr, jpeg, zeroPadding: Int(ElementWalker.maxReadLength))
        #expect(throws: AudioFailure.damaged) { try read(file(itemData: [cover])) }
        let last = try file([], layout: .init(moovLast: true))
        let open = try #require(last.firstRange(of: Data("mdat".utf8)))
        var endless = last
        endless.replaceSubrange(open.lowerBound - 4..<open.lowerBound, with: [0, 0, 0, 0])
        #expect(throws: AudioFailure.damaged) { try read(endless) }
    }

    @Test func aFileCutAnywhereFailsCleanly() throws {
        let data = try file([text(MP4.title, "Title"), MP4Writer.item(MP4.covr, jpeg, type: 13)])
        // One file rewritten for every cut rather than a folder each
        try Fixtures.onDisk(Data(), named: "Song.m4a") { url in
            for length in 0..<data.count {
                try data.prefix(length).write(to: url)
                do {
                    _ = try FileTags(reading: url)
                } catch {
                    #expect(error is AudioFailure, "cut at \(length)")
                }
                _ = FileTags.picture(reading: url)
            }
        }
    }
}
