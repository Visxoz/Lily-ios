import Foundation
import Testing
@testable import YTMCore

@Suite struct LyricsPickTests {
    @Test func picksKeepTheMostRecentlySet() throws {
        var picks = LyricsPicks()
        for index in 0...LyricsPicks.limit { picks["\(index)"] = LyricsPick(tenths: 1) }
        #expect(picks["0"] == LyricsPick(), "the oldest goes past the limit")
        picks["1"].source = .kugou
        picks["2"] = LyricsPick()
        picks["new"] = LyricsPick(tenths: 2)
        picks["extra"] = LyricsPick(tenths: 2)
        #expect(picks["1"] == LyricsPick(source: .kugou, tenths: 1), "set again, so kept")
        #expect(picks["2"] == LyricsPick(), "automatic and on time needs no entry")
        #expect(picks["3"] == LyricsPick(), "the oldest left")
        #expect(picks["4"] == LyricsPick(tenths: 1))
        let saved = try JSONDecoder().decode(LyricsPicks.self, from: JSONEncoder().encode(picks))
        #expect(saved["1"] == picks["1"] && saved["extra"] == picks["extra"])
    }

    @Test func picksSavedBeforeReportsStillLoad() throws {
        let old = Data(#"{"songs":[{"id":"a","pick":{"source":"kugou","tenths":3}}]}"#.utf8)
        let picks = try JSONDecoder().decode(LyricsPicks.self, from: old)
        #expect(picks["a"] == LyricsPick(source: .kugou, tenths: 3))
        let huge = try JSONDecoder().decode(LyricsPick.self, from: Data(#"{"tenths":9223372036854775807}"#.utf8))
        #expect(huge.tenths == LyricsPick.maxTenths, "a damaged backup's")
    }

    @Test func lyricsAreTracedToTheirSiteByCredit() {
        #expect(LyricsSource(of: Lyrics(lines: [], source: KuGou.source)) == .kugou)
        #expect(LyricsSource(of: Lyrics(lines: [], source: "Source: Musixmatch")) == .youtube, "YouTube's licensors vary")
        #expect(LyricsSource(of: Lyrics(lines: [], source: Lyrics.fromFile)) == nil)
    }
}
