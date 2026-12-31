import Foundation
import Testing
@testable import YTMCore

@Suite struct LRCTests {
    @Test func readsEveryStampOfALine() throws {
        let lyrics = try #require(LRC.lyrics("[00:01.50]One\n[00:03.00] [00:05.250]Chorus\n[00:04.00][Two]", source: "S"))
        #expect(lyrics == Lyrics(lines: ["One", "Chorus", "[Two]", "Chorus"], starts: [1.5, 3, 4, 5.25], source: "S"))
    }

    @Test func stampsThatNeverMoveOnAreNoTimes() throws {
        let untimed = try #require(LRC.lyrics("[00:00.00]One\n[00:00.00]Two\n[00:00.10]Three\n[00:09.00]Four", source: "S"))
        #expect(untimed == Lyrics(lines: ["One", "Two", "Three", "Four"], source: "S"))
        let doubled = try #require(LRC.lyrics("[00:01.00]One\n[00:01.00]Uno\n[00:04.00]Two\n[00:04.00]Dos", source: "S"))
        #expect(doubled.isSynced, "each line beside its translation")
        let saved = try JSONEncoder().encode(Lyrics(lines: untimed.lines, starts: [0, 0, 0.1, 9], source: "S"))
        #expect(try JSONDecoder().decode(Lyrics.self, from: saved) == untimed, "saved by an earlier version")
        let stuck = "[00:00.00]One\n[00:00.00]Two\n[00:00.00]Three\n[00:00.00]Four"
        #expect(Lyrics(embedded: [stuck, "[00:01.00]Timed"])?.lines == ["Timed"])
    }

    @Test func refusesMoreLinesThanAnySongHas() throws {
        let chorus = { (times: Int) in String(repeating: "[00:01.00]", count: times) + "Chorus" }
        let most = try #require(LRC.lyrics(chorus(Lyrics.maxLines), source: "S"))
        #expect(LRC.lyrics(chorus(Lyrics.maxLines + 1), source: "S") == nil)
        #expect(LRCLIB.lyrics(synced: nil, plain: String(repeating: "la\n", count: Lyrics.maxLines + 1)) == nil)
        #expect(try JSONDecoder().decode(Lyrics.self, from: JSONEncoder().encode(most)) == most)
        let saved = try JSONEncoder().encode(Lyrics(lines: Array(repeating: "la", count: Lyrics.maxLines + 1)))
        #expect(throws: DecodingError.self, "saved before the limit") { try JSONDecoder().decode(Lyrics.self, from: saved) }
    }

    @Test func skipsMetadataAndHonoursTheOffset() {
        let text = "[ar:Someone]\r\n[ti:Something]\r\n[length:03:19.13]\r\n[offset:+500]\r\n[00:02.00]One\r\n[01:00.00]Two\r\n"
        #expect(LRC.lyrics(text, source: "") == Lyrics(lines: ["One", "Two"], starts: [1.5, 59.5]))
        #expect(LRC.lyrics("\u{FEFF}[00:01.00]One", source: "")?.lines == ["One"], "a byte order mark")
    }

    private func words(_ words: (String, Double, Double)...) -> [Lyrics.Word] {
        words.map { Lyrics.Word(text: $0.0, start: $0.1, end: $0.2) }
    }

    @Test func timesWordsByTheirStamps() {
        let lyrics = LRC.lyrics("[00:01.00]<00:01.00>Alpha <00:01.40>beta<00:02.00>\n[00:02.00] <00:02.00> Gamma <00:02.50> delta\n[00:03.00]a <3 b", source: "")
        #expect(lyrics?.lines == ["Alpha beta", "Gamma delta", "a <3 b"])
        // No end stamp, so the last word runs to the next line.
        #expect(lyrics?.words == [words(("Alpha ", 1, 1.4), ("beta", 1.4, 2)), words(("Gamma ", 2, 2.5), ("delta", 2.5, 3)), []])
        // An end stamp after trailing space sits past the trimmed text.
        let trailing = LRC.lyrics("[00:01.00]<00:01.00>Alpha <00:01.40>beta <00:02.00>", source: "")
        #expect(trailing?.lines == ["Alpha beta"])
        #expect(trailing?.words == [words(("Alpha ", 1, 1.4), ("beta", 1.4, 2))])
    }

    @Test func wordsKeepTheTextBeforeThemAndTheOffset() {
        let lyrics = LRC.lyrics("[offset:500]\n[00:02.00]Oh, <00:02.50>yeah<00:03.00><00:03.50> now<00:04.00>", source: "")
        #expect(lyrics == Lyrics(lines: ["Oh, yeah now"], starts: [1.5], words: [words(("Oh, ", 1.5, 2), ("yeah", 2, 2.5), (" now", 3, 3.5))]))
    }

    @Test func malformedWordStampsFallBackToTheLine() {
        let text = "[00:01.00]<00:02.00>Back <00:01.00>wards\n[00:03.00][00:09.00]<00:03.00>Twice <00:03.50>sung\n[00:05.00]<00:05.00>Fine <0x:05.50>still\n[00:06.00]Too <00:05.50>soon"
        let lyrics = LRC.lyrics(text, source: "")
        #expect(lyrics?.lines == ["Back wards", "Twice sung", "Fine <0x:05.50>still", "Too soon", "Twice sung"])
        // A bad stamp is text, leaving one stamp that times nothing, a word before its line is backwards.
        #expect(lyrics?.words.isEmpty == true)
    }

    @Test func sortsByStartKeepingTheFilesOrder() {
        let lyrics = LRC.lyrics("[00:05.00]Late\n[00:01.00]Early\n[00:05.00]Also late", source: "")
        #expect(lyrics == Lyrics(lines: ["Early", "Late", "Also late"], starts: [1, 5, 5]))
    }

    @Test func aBareStampIsAPause() {
        let lyrics = LRC.lyrics("[00:01.00]One\n[00:04.00]\n[00:09.00]  \n", source: "")
        #expect(lyrics?.lines == ["One", "♪", "♪"])
    }

    @Test func unstampedTextIsNone() {
        #expect(LRC.lyrics("", source: "") == nil)
        #expect(LRC.lyrics("[ar:Someone]\nplain words\n[0:xx]not a stamp", source: "") == nil)
    }

    @Test func aFilesTimedLyricsTagWinsElseTheFirstAsItIs() {
        #expect(Lyrics(embedded: ["Plain", "[00:01.00]Timed"]) == Lyrics(lines: ["Timed"], starts: [1], source: Lyrics.fromFile))
        #expect(Lyrics(embedded: ["One\rTwo\r\n\nThree", "Other"]) == Lyrics(lines: ["One", "Two", "", "Three"], source: Lyrics.fromFile))
        #expect(Lyrics(embedded: []) == nil)
    }
}

@Suite struct LRCLIBTests {
    private let track = Track(id: "dummyVideo1", title: "Dummy Song", artists: [ArtistRef(id: nil, name: "Dummy Artist")], duration: 200)

    private func answer(_ lyrics: String) -> Data {
        Data(#"""
            {"id":390,"trackName":"Dummy Song","artistName":"Dummy Artist","albumName":"Dummy Album","duration":200.0,\#(lyrics),"hasWordSync":false,"lyricsfile":null}
            """#.utf8)
    }

    @Test func prefersSyncedLyrics() throws {
        let data = answer(#""instrumental":false,"plainLyrics":"Alpha\nBeta","syncedLyrics":"[00:13.13]Alpha\n[00:16.56]\n[00:27.16]Beta""#)
        let expected = Lyrics(lines: ["Alpha", "♪", "Beta"], starts: [13.13, 16.56, 27.16], source: "Source: LRCLIB")
        #expect(try LRCLIB.lookup(data, for: track) == .lyrics(expected))
    }

    @Test func fallsBackToPlainLyrics() throws {
        let data = answer(#""instrumental":false,"plainLyrics":"Alpha\n\nBeta\n","syncedLyrics":null"#)
        #expect(try LRCLIB.lookup(data, for: track) == .lyrics(Lyrics(lines: ["Alpha", "", "Beta"], source: "Source: LRCLIB")))
    }

    @Test func anInstrumentalIsNone() throws {
        #expect(try LRCLIB.lookup(answer(#""instrumental":true,"plainLyrics":null,"syncedLyrics":null"#), for: track) == .instrumental)
        #expect(try LRCLIB.lookup(answer(#""instrumental":true,"plainLyrics":"","syncedLyrics":"[00:00.00]""#), for: track) == .instrumental)
    }

    @Test func anotherSongIsNoneAndMalformedJSONThrows() throws {
        var other = track
        other.title = "Another Tune Entirely"
        #expect(try LRCLIB.lookup(answer(#""instrumental":false,"plainLyrics":"Alpha","syncedLyrics":"[00:01.00]Alpha""#), for: other) == .miss)
        #expect(throws: YTMError.unreadable) {
            try LRCLIB.lookup(Data("<html></html>".utf8), for: track)
        }
    }

    @Test func searchesForTheFirstTimedRecordOfTheSong() throws {
        let records = Data(#"""
            [{"trackName":"Dummy Song","artistName":"Dummy Artist","duration":198.4,"instrumental":false,"plainLyrics":"Plain","syncedLyrics":null},
             {"trackName":"Dummy Song","artistName":"Dummy Artist","duration":230,"instrumental":false,"plainLyrics":"Far","syncedLyrics":"[00:01.00]Far"},
             {"trackName":"Dummy Song","artistName":"Dummy Artist","duration":201.6,"instrumental":false,"plainLyrics":"Timed","syncedLyrics":"[00:01.00]Timed"}]
            """#.utf8)
        #expect(try LRCLIB.lyrics(searched: records, for: track) == Lyrics(lines: ["Timed"], starts: [1], source: "Source: LRCLIB"))
        #expect(try LRCLIB.lyrics(searched: Data("[]".utf8), for: track) == nil)
        #expect(throws: YTMError.unreadable) {
            try LRCLIB.lyrics(searched: Data("<html></html>".utf8), for: track)
        }
    }

    @Test func exactMatchInstrumentalSkipsSearchFallback() async throws {
        var paths: [String] = []
        let exactInstrumental = answer(#""instrumental":true,"plainLyrics":null,"syncedLyrics":null"#)
        let result = try await LRCLIB.lyrics(for: track) { path, _ in
            paths.append(path)
            return path == "/api/get" ? exactInstrumental : Data("[]".utf8)
        }
        #expect(result == nil)
        #expect(paths == ["/api/get"], "matching instrumental skips /api/search")

        // An instrumental for a different song does not short-circuit /api/search
        var fallbackPaths: [String] = []
        let wrongInstrumental = Data(#"""
            {"id":391,"trackName":"Other Song","artistName":"Other Artist","duration":200.0,"instrumental":true,"plainLyrics":null,"syncedLyrics":null}
            """#.utf8)
        let searchRecords = Data(#"""
            [{"trackName":"Dummy Song","artistName":"Dummy Artist","duration":200.0,"instrumental":false,"plainLyrics":"Alpha","syncedLyrics":"[00:01.00]Alpha"}]
            """#.utf8)
        let recovered = try await LRCLIB.lyrics(for: track) { path, _ in
            fallbackPaths.append(path)
            return path == "/api/get" ? wrongInstrumental : searchRecords
        }
        #expect(fallbackPaths == ["/api/get", "/api/search"])
        #expect(recovered == Lyrics(lines: ["Alpha"], starts: [1], source: "Source: LRCLIB"))
    }

    @Test func lrcParsesShortAndColonFractionsRejectsFourDigitsAndPreservesLeadingWhitespaceUTF8Words() {
        let text = "[00:01.5]One digit\n[00:02:25]Colon fraction\n[00:03.1234]Too many\n[00:04.00]<00:04.00>  <00:04.50>東京 <00:05.00>夜"
        let lyrics = LRC.lyrics(text, source: "test")
        #expect(lyrics?.lines == ["One digit", "Colon fraction", "東京 夜"])
        #expect(lyrics?.starts == [1.5, 2.25, 4.0])
        #expect(lyrics?.words.count == 3)
        #expect(lyrics?.words[2].map(\.text) == ["東京 ", "夜"])
    }
}
