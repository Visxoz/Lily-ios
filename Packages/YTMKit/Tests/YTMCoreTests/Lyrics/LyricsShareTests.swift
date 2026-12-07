import Testing
@testable import YTMCore

@Suite struct LyricsShareTests {
    /// Seven sung lines with a break at 3, two seconds apart, the last without an end
    private let lyrics = Lyrics(
        lines: ["a", "b", "c", "♪", "d", "e", "f", "g"], starts: [10, 12, 14, 16, 18, 20, 22, 24],
        ends: [11, 13, 15, 17, 19, 21, 23, 0]
    )

    @Test func picksOneRunSkippingBreaks() {
        #expect(lyrics.pickable == [0, 1, 2, 4, 5, 6, 7])
        #expect(lyrics.pickStart(at: nil) == 0 && lyrics.pickStart(at: 3) == 4 && lyrics.pickStart(at: 9) == 7)
        #expect(Lyrics(lines: ["♪"]).pickStart(at: 0) == nil)
        #expect(lyrics.picking(3, in: 2...2) == 2...2, "a break is never picked")
        #expect(lyrics.picking(4, in: 2...2) == 2...4, "joins across the break")
        #expect(lyrics.picking(2, in: 2...4) == 4...4, "an end drops off")
        #expect(lyrics.picking(4, in: 2...4) == 2...2)
        #expect(lyrics.picking(1, in: 2...4) == 1...4)
        #expect(lyrics.picking(6, in: 0...5) == 1...6, "the break doesn't count towards five")
        #expect(lyrics.picking(0, in: 1...7) == 0...5)
        #expect(lyrics.picking(7, in: 0...1) == 7...7, "any other starts afresh")
        #expect(lyrics.picking(1, in: 0...2) == 1...1, "inside the run too")
        #expect(lyrics.picking(0, in: 0...0) == 0...0)
    }

    @Test func clipLeadsInAndTailsOff() {
        #expect(lyrics.clip(0...2) == 9.5..<16.5)
        #expect(lyrics.clip(3...3) == nil, "a break alone has nothing to sing")
        #expect(Lyrics(lines: ["a"]).clip(0...0) == nil, "unsynced")
        let first = Lyrics(lines: ["a"], starts: [0.25])
        #expect(first.clip(0...0) == 0..<6.75, "no lead before the song, a last line without an end holds five seconds")
        let long = Lyrics(lines: ["a", "b"], starts: [0, 100])
        #expect(long.clip(0...1) == 0..<30, "capped")
        let words = Lyrics(lines: ["a b"], starts: [5], ends: [9], words: [[.init(text: "a ", start: 5, end: 6), .init(text: "b", start: 6, end: 7)]])
        #expect(words.clip(0...0) == 4.5..<8.5, "words end it, not the line")
    }

    @Test func lineTimedWordsShareTheLineByLength() {
        let words = Lyrics.spread("ab cd", from: 10, to: 15)
        #expect(words.map(\.text) == ["ab ", "cd"])
        #expect(words.map(\.start) == [10, 13] && words.map(\.end) == [13, 15])
        #expect(Lyrics.spread("歌う", from: 0, to: 2).map(\.text) == ["歌", "う"], "no spaces, letter by letter")
        #expect(lyrics.timedWords(7).last?.end == 29, "the last line holds five seconds")
        #expect(lyrics.timedWords(0) == [.init(text: "a", start: 10, end: 11)])
    }
}
