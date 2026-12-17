import Foundation
import Testing
@testable import YTMCore

@Suite struct UncensorTests {
    /// Lines both sites share, so the donor agrees with the song as a whole
    private let rest = ["Never gonna stop it now", "Running through the night again", "Holding on until the end"]

    private func lyrics(_ first: String) -> Lyrics {
        Lyrics(lines: [first] + rest)
    }

    /// The first line after filling from `donors`' first lines
    private func filled(_ line: String, from donors: String...) -> String {
        lyrics(line).uncensored(from: donors.map(lyrics)).lines[0]
    }

    @Test func fillsMasksThatFitBetweenAgreeingNeighbours() {
        #expect(filled("I don't give a f**k about it", from: "I don't give a fuck about it") == "I don't give a fuck about it")
        #expect(filled("What the **** is this?", from: "what the hell is this") == "What the hell is this?", "punctuation and case kept")
        #expect(filled("Shut up, b***h, and go", from: "Shut up, bitch, and go") == "Shut up, bitch, and go")
        #expect(filled("Damn, that's s**t", from: "Damn, that's shit") == "Damn, that's shit", "the line's end counts as a neighbour")
    }

    @Test func leavesMasksNothingVouchesFor() {
        #expect(filled("What the ***** you did", from: "What the hell you did") == "What the ***** you did", "another length")
        #expect(filled("That's s**t to me", from: "That's fuck to me") == "That's s**t to me", "a letter shown differs")
        #expect(filled("What the f**k you did", from: "What the fuck they did") == "What the f**k you did", "a neighbour differs")
        #expect(filled("What the f**k you did", from: "What the f**k you did") == "What the f**k you did", "censored there too")
        #expect(filled("****", from: "fuck") == "****", "no real neighbour")
        #expect(filled("**** ****", from: "fuck that") == "**** ****", "masked neighbours prove nothing")
        #expect(filled("What the **** is this", from: "What the hell is this", "What the heck is this") == "What the **** is this", "donors differ")
    }

    @Test func leavesLyricsOfAnotherSongAlone() {
        let other = Lyrics(lines: ["What the hell you did", "Something else entirely here", "Nothing alike at all", "Not one line shared"])
        #expect(lyrics("What the **** you did").uncensored(from: [other]).lines[0] == "What the **** you did")
    }

    @Test func keepsEveryWordsTimingAndSwapsBack() {
        let words: [Lyrics.Word] = [
            .init(text: "Look ", start: 1, end: 1.3), .init(text: "what ", start: 1.3, end: 1.6), .init(text: "the ", start: 1.6, end: 1.8),
            .init(text: "f**", start: 1.8, end: 2), .init(text: "k ", start: 2, end: 2.2), .init(text: "you ", start: 2.2, end: 2.5),
            .init(text: "did", start: 2.5, end: 3),
        ]
        let censored = Lyrics(lines: ["Look what the f**k you did"] + rest, starts: [1, 4, 7, 10], words: [words, [], [], []])
        let filled = censored.uncensored(from: [lyrics("Look what the fuck you did")])
        #expect(filled.lines[0] == "Look what the fuck you did")
        #expect(filled.words[0].map(\.text) == ["Look ", "what ", "the ", "fuc", "k ", "you ", "did"])
        #expect(filled.words[0].map(\.start) == words.map(\.start) && filled.starts == censored.starts)
        #expect(filled.filled && filled.refills == [0: "Look what the f**k you did"])
        let back = filled.filling(false)
        #expect(back.lines == censored.lines && back.words == censored.words)
        #expect(back.filling(true) == filled)
        #expect(censored.filling(false) == censored, "nothing to swap")
    }

    @Test func skipsWordsThatDontSpellTheLine() {
        let censored = Lyrics(
            lines: ["Look what the f**k you did"] + rest, starts: [1, 4, 7, 10],
            words: [[.init(text: "Look what the f**k", start: 1, end: 2)], [], [], []]
        )
        #expect(censored.uncensored(from: [lyrics("Look what the fuck you did")]) == censored)
    }

    @Test func survivesSavingWithBothForms() throws {
        let filled = lyrics("What the **** is this").uncensored(from: [lyrics("What the hell is this")])
        #expect(try JSONDecoder().decode(Lyrics.self, from: JSONEncoder().encode(filled)) == filled)
    }

    @Test func detectsCensoredWordsUsingTheSameRulesAsUncensor() {
        #expect(Lyrics(lines: ["What the f**k"]).hasCensoredWords)
        #expect(Lyrics(lines: ["****"]).hasCensoredWords)
        #expect(!Lyrics(lines: ["Just a single * star"]).hasCensoredWords)
        #expect(!Lyrics(lines: ["Clean line"]).hasCensoredWords)
    }
}
