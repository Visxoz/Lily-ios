import Foundation
import Testing
@testable import YTMCore

@Suite struct NetEaseTests {
    /// Cut down from music.163.com's /api/search/get answer
    private let search = Data(#"""
        {"result":{"songs":[
          {"album":{"name":"Blinding Lights","id":83768303},"duration":200045,"artists":[{"name":"The Weeknd","id":185858}],"name":"Blinding Lights","id":1406633327},
          {"album":{"name":"After Hours (Deluxe)","id":142157337},"duration":201500,"artists":[{"name":"The Weeknd","id":185858}],"name":"Blinding Lights","id":1930178107},
          {"album":{"name":"Covers"},"duration":200000,"artists":[{"name":"Someone Else"}],"name":"Blinding Lights","id":7},
          {"duration":200000,"artists":[{"name":"The Weeknd"}],"name":"No ID"}
        ],"songCount":4},"code":200}
        """#.utf8)

    @Test func picksTheNearestLengthOfTheTracksOwnSong() throws {
        let track = Track(id: "a", title: "Blinding Lights", artists: [ArtistRef(id: nil, name: "The Weeknd")], duration: 200)
        #expect(try NetEase.songs(in: search).map(\.id) == ["1406633327", "1930178107", "7"], "a song without an ID is dropped")
        #expect(try NetEase.id(in: search, for: track) == "1406633327")
        let other = Track(id: "b", title: "Save Your Tears", artists: [ArtistRef(id: nil, name: "The Weeknd")], duration: 200)
        #expect(try NetEase.id(in: search, for: other) == nil)
        #expect(try NetEase.songs(in: Data(#"{"result":{"songCount":0},"code":200}"#.utf8)).isEmpty)
    }

    @Test func pickerDownloadsAtMostOnePageOfDistinctRecords() throws {
        let rows = [-1, 1, 1, 2, 3, 4, 5, 6].map { id in
            #"{"id":\#(id),"name":"Song","artists":[{"name":"Artist"}],"duration":\#(200_000 + id * 1_000)}"#
        }
        let records = Data(#"{"result":{"songs":[\#(rows.joined(separator: ","))]},"code":200}"#.utf8)
        #expect(try NetEase.songs(in: records, forPicker: true).map(\.id) == ["1", "2", "3", "4", "5"])
        let track = Track(id: "a", title: "Song", artists: [ArtistRef(id: nil, name: "Artist")], duration: 206)
        #expect(try NetEase.id(in: records, for: track) == "6", "automatic matching still sees all the versions")
    }

    @Test func searchesThenFetchesUnlessBlocked() async throws {
        let track = Track(id: "a", title: "Tune", artists: [ArtistRef(id: nil, name: "Band")], duration: 186)
        let songs = Data(#"{"result":{"songs":[{"id":42,"name":"Tune","artists":[{"name":"Band"}],"duration":186000}]},"code":200}"#.utf8)
        let answer = Data(#"{"lrc":{"lyric":"[00:01.00]Hello\n"},"code":200}"#.utf8)
        let lyrics = try await NetEase.lyrics(for: track) { path, _ in path == "/api/search/get" ? songs : answer }
        #expect(lyrics?.lines == ["Hello"])
        await #expect(throws: YTMError.unreadable, "a block isn't a miss") {
            try await NetEase.lyrics(for: track) { _, _ in Data(#"{"code":-460,"msg":"Cheating"}"#.utf8) }
        }
    }

    @Test func readsTimedLinesWithoutTheCredits() throws {
        // Cut down from /api/song/lyric for the song above
        let answer = Data(#"""
            {"sgc":false,"lrc":{"version":9,"lyric":"[00:00.000] 制作人 : The Weeknd/Max Martin\n[00:01.000] 作词 : Max Martin/Abel \"The Weeknd\" Tesfaye\n[00:13.564]Yeah\n[00:14.231]\n[00:27.244]I've been tryna call\n[00:30.028]I've been on my own for long enough\n"},"code":200}
            """#.utf8)
        let lyrics = try #require(try NetEase.lyrics(answer))
        #expect(lyrics.lines == ["Yeah", "♪", "I've been tryna call", "I've been on my own for long enough"])
        #expect(lyrics.starts == [13.564, 14.231, 27.244, 30.028])
        #expect(lyrics.source == "Source: NetEase Cloud Music")
    }

    @Test func keepsACreditShapedLineOnceSingingStarts() throws {
        let answer = Data(#"""
            {"lrc":{"lyric":"[by:someone]\n[00:00.000] 作曲 : Max Martin\n[00:01.000] Mixing Engineer : Serban\n[00:02.000] 母带 : Tom\n[00:12.000]Oh\n[00:00.000] 编曲 : Oscar\n[00:20.000]Baby : don't go\n"},"code":200}
            """#.utf8)
        let lyrics = try #require(try NetEase.lyrics(answer))
        // A credit whose name has spaces isn't caught, but doesn't end the head either
        #expect(lyrics.lines == ["Mixing Engineer : Serban", "Oh", "Baby : don't go"])
        #expect(lyrics.starts == [1, 12, 20])
    }

    @Test func noLyricsForAnInstrumentalOrEmptyAnswerWhileErrorsThrow() throws {
        #expect(try NetEase.lyrics(Data(#"{"lrc":{"version":1,"lyric":""},"code":200}"#.utf8)) == nil)
        #expect(try NetEase.lyrics(Data(#"{"pureMusic":true,"lrc":{"lyric":"[00:00.00]纯音乐，请欣赏\n"},"code":200}"#.utf8)) == nil)
        #expect(try NetEase.lyrics(Data(#"{"nolyric":true,"code":200}"#.utf8)) == nil)
        #expect(throws: YTMError.unreadable) {
            try NetEase.lyrics(Data(#"{"lrc":{"lyric":"[00:01.00]Hi\n"},"code":400}"#.utf8))
        }
        #expect(throws: YTMError.unreadable) {
            try NetEase.songs(in: Data(#"{"code":-460,"msg":"Cheating"}"#.utf8))
        }
        #expect(throws: YTMError.unreadable) {
            try NetEase.songs(in: Data("<html>blocked</html>".utf8))
        }
    }
}
