import Foundation
import Testing
@testable import YTMCore

@Suite struct LyricsSearchTests {
    @Test func listsEveryRecordWithLyricsWhateverTheSong() throws {
        let records = Data(#"""
            [{"id":11,"trackName":"Other Song","artistName":"Someone","duration":198.6,"instrumental":false,"plainLyrics":"Plain","syncedLyrics":null},
             {"id":12,"trackName":"Tune","artistName":"Band","duration":120,"instrumental":true,"plainLyrics":null,"syncedLyrics":null},
             {"trackName":"No ID","artistName":"Band","duration":120,"plainLyrics":"Lost","syncedLyrics":null},
             {"id":13,"trackName":"Song","duration":201,"plainLyrics":"Timed","syncedLyrics":"[00:01.00]Timed"}]
            """#.utf8)
        let found = try LRCLIB.results(records)
        #expect(found.map(\.id) == ["lrclib/11", "lrclib/13"], "an instrumental or a record without an ID can't be picked")
        #expect(found[0].title == "Other Song" && found[0].artist == "Someone" && found[0].duration == 199 && !found[0].lyrics.isSynced)
        #expect(found[1].artist == "" && found[1].lyrics == Lyrics(lines: ["Timed"], starts: [1], source: "Source: LRCLIB"))
        #expect(try LRCLIB.results(Data("{}".utf8)).isEmpty)
        #expect(throws: YTMError.unreadable) { try LRCLIB.results(Data("<html>".utf8)) }
        let endless = try LRCLIB.results(Data(#"[{"id":14,"trackName":"Song","duration":1e300,"plainLyrics":"Plain"}]"#.utf8))
        #expect(endless.count == 1 && endless.first?.duration == nil, "a length past what an Int holds")
    }

    @Test func listsRepeatUploadsOnce() throws {
        let records = Data(#"""
            [{"id":1,"trackName":"Song","artistName":"Band","duration":200.2,"syncedLyrics":"[00:01.00]A"},
             {"id":2,"trackName":"Song","artistName":"Band","duration":199.8,"syncedLyrics":"[00:01.00]B"},
             {"id":3,"trackName":"Song","artistName":"Band","duration":200,"plainLyrics":"A"},
             {"id":4,"trackName":"Song","artistName":"Band","duration":263,"syncedLyrics":"[00:01.00]A"}]
            """#.utf8)
        #expect(try LRCLIB.results(records).map(\.id) == ["lrclib/1", "lrclib/3", "lrclib/4"], "only rows that read differently")
    }

    @Test func startsFromTheNamesTheSitesFileSongsUnder() {
        let track = Track(id: "a", title: "Song (Official Video)", artists: [ArtistRef(id: nil, name: "Band - Topic")], duration: 200)
        let names = LyricsSearch.names(of: track)
        #expect(names.title == "Song" && names.artist == "Band")
    }

    @Test func aPickedRecordIsKeptButNotByOlderSaves() throws {
        let pick = LyricsPick(source: .lrclib, tenths: 2, record: "13")
        #expect(try JSONDecoder().decode(LyricsPick.self, from: JSONEncoder().encode(pick)) == pick)
        #expect(pick.untimed == LyricsPick(source: .lrclib, record: "13"), "fetching it needs the record")
        let old = try JSONDecoder().decode(LyricsPick.self, from: Data(#"{"source":"lrclib","tenths":0}"#.utf8))
        #expect(old.record == nil)
    }
}
