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
}
