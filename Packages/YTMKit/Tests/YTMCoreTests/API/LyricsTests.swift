import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct LyricsTests {
    private func timed(_ lines: String) throws -> JSON {
        try json(#"""
            {"contents":{"elementRenderer":{"newElement":{"type":{"componentType":{"model":{"timedLyricsModel":{"lyricsData":{
              "timedLyricsData":[\#(lines)],"sourceMessage":"Source: Musixmatch"}}}}}}}},"frameworkUpdates":{"big":[1,2,3]}}
            """#)
    }

    @Test func choosesOtherSitesOnlyWhereTheyAgreeWithYouTube() {
        let words = [[Lyrics.Word(text: "Alpha", start: 1, end: 2)], [Lyrics.Word(text: "Beta", start: 3, end: 4)]]
        let youtube = Lyrics(lines: ["Alpha", "Beta"], starts: [1, 3])
        let plain = Lyrics(lines: ["Alpha", "Beta"])
        let apple = Lyrics(lines: ["Alpha", "Beta"], starts: [1, 3], words: words, source: "Source: lrc.red")
        let late = Lyrics(lines: ["Alpha", "Beta"], starts: [5, 7], words: words, source: "Source: lrc.red")
        let other = Lyrics(lines: ["Gamma", "Delta"], starts: [1, 3], source: "Source: LRCLIB")
        let community = Lyrics(lines: ["Alpha", "Beta"], starts: [1.2, 3.2], source: "Source: LRCLIB")
        let lines = Lyrics(lines: ["Alpha", "Beta"], starts: [1.1, 3.1], source: "Source: lrc.red")
        let kugou = Lyrics(lines: ["Alpha", "Beta"], starts: [1.3, 3.3], words: words, source: "Source: KuGou")
        func chosen(_ own: Lyrics?, apple: Lyrics? = nil, kugou: Lyrics? = nil, community: Lyrics? = nil) -> Lyrics? {
            let checked = Lyrics.checking(against: own)
            return Lyrics.chosen(youtube: own, apple: [apple].compactMap(checked), others: [kugou, community].compactMap(checked))
        }
        #expect(chosen(youtube, apple: apple, kugou: kugou) == apple)
        #expect(chosen(youtube, apple: late) == youtube, "out of time with the recording")
        #expect(chosen(youtube, apple: plain) == youtube, "untimed never beats timed")
        #expect(chosen(youtube, apple: lines, kugou: kugou) == kugou, "words beat lines")
        #expect(chosen(youtube, apple: lines) == lines)
        #expect(chosen(plain, kugou: kugou) == kugou, "timing YouTube's words lack")
        #expect(chosen(plain, kugou: other) == plain, "another song's")
        #expect(chosen(nil, apple: apple, community: community) == apple)
        #expect(chosen(plain, community: community) == community)
        #expect(chosen(plain, community: other) == plain, "another song's")
        #expect(chosen(plain, community: plain) == plain, "untimed adds nothing to YouTube's")
        #expect(chosen(nil, community: plain) == plain, "better than none")
        #expect(chosen(nil) == nil)
    }

    private func words(_ spans: [(Double, Double)]) -> [Lyrics.Word] {
        spans.map { Lyrics.Word(text: "la ", start: $0.0, end: $0.1) }
    }

    @Test func sungByWordsJoinsThoseABreathApart() {
        let lyrics = Lyrics(
            lines: ["One", "Two", "Three"], starts: [1, 5, 20],
            // Out of order, overlapping, and one ending before it starts; a line without words is sung as a line.
            words: [words([(1, 1.5), (1.9, 2.4), (3.1, 3.5)]), words([(6, 7), (5, 6.5), (9, 8)]), []]
        )
        #expect(lyrics.sung == [1..<2.4, 3.1..<3.5, 5..<7, 20..<25])
        #expect(lyrics.sungDetail?.exactEnds == [true, true, true, false])
    }

    @Test func sungDetailMarksSyntheticOpenWordEndAsApproximate() {
        // Enhanced LRC leaves `ends` empty, so a last word over 1.5 s gets capped at `lineEnd(i)` and isn't exact
        let openLong = Lyrics(lines: ["One"], starts: [10], words: [words([(10, 10.5), (10.5, 15)])])
        #expect(openLong.sungDetail?.exactEnds == [false])
        // A short final word, 1.5 s or less, stays exact even when it lands on `lineEnd(i)` with empty `ends`
        let openShort = Lyrics(lines: ["One", "♪"], starts: [10, 11.5], words: [words([(10, 10.5), (10.5, 11.5)]), []])
        #expect(openShort.sungDetail?.exactEnds == [true])
        // Explicit line `ends` vouch for the timing, so even a long final word stays exact
        let closedLong = Lyrics(lines: ["One"], starts: [10], ends: [15], words: [words([(10, 10.5), (10.5, 15)])])
        #expect(closedLong.sungDetail?.exactEnds == [true])
        // Merging across `sungGap` takes exactness from whichever span ends last, and a tie counts as exact
        var tieUpgrade = Lyrics(lines: ["One"], starts: [10], ends: [15])
        tieUpgrade.backgroundWords = [words([(12, 15)])]
        #expect(tieUpgrade.sungDetail?.spans == [10..<15] && tieUpgrade.sungDetail?.exactEnds == [true])
        var earlierExact = Lyrics(lines: ["One"], starts: [10], ends: [15])
        earlierExact.backgroundWords = [words([(10.2, 13)])]
        #expect(earlierExact.sungDetail?.spans == [10..<15] && earlierExact.sungDetail?.exactEnds == [false])
    }

    @Test func sungByLinesRunsToTheNextAtMostAWhile() {
        #expect(Lyrics(lines: ["One", "♪", "Two", "Three"], starts: [0, 10, 12, 13]).sung == [0..<5, 12..<18])
    }

    @Test func sungByLinesEndsWhereTheyEnd() {
        // Shorter than the cap, longer, past the next line, and not after its start.
        let lyrics = Lyrics(lines: ["One", "♪", "Two", "Three", "♪", "Four"], starts: [0, 10, 12, 22, 25, 35], ends: [3, 11, 20, 40, 31, 34])
        #expect(lyrics.sung == [0..<3, 12..<17, 22..<25, 35..<40])
    }

    @Test func sungCountsBackgroundVocals() {
        var lyrics = Lyrics(lines: ["One"], starts: [1], words: [words([(1, 2)])])
        lyrics.backgroundWords = [words([(4, 5)])]
        #expect(lyrics.sung == [1..<2, 4..<5])
    }

    @Test func decodesLyricsSavedBeforeRefills() throws {
        let saved = #"""
            {"lines":["One"],"starts":[1],"ends":[],"words":[],"translations":[],"romanised":[],
            "trailing":{"indexes":[]},"background":[],"backgroundWords":[],"source":"S"}
            """#
        #expect(try JSONDecoder().decode(Lyrics.self, from: Data(saved.utf8)) == Lyrics(lines: ["One"], starts: [1], source: "S"))
        let duet = Lyrics(lines: ["One", "Two"], trailing: [1], background: ["", "(two)"], backgroundWords: [[], words([(1, 2)])])
        #expect(try JSONDecoder().decode(Lyrics.self, from: JSONEncoder().encode(duet)) == duet)
    }

    @Test func sungIsUnknownWithoutTiming() {
        #expect(Lyrics(lines: ["One", "Two"]).sung == nil)
        #expect(Lyrics(lines: []).sung == nil)
        #expect(Lyrics(lines: ["", "♪"], starts: [0, 4]).sung == nil)
    }

    @Test func peeksAtTheLineSungOrANoteThroughABreak() {
        let timed = Lyrics(lines: ["One", "♪", "Two"], starts: [1, 2, 3])
        #expect(timed.peekLine(at: 0, translations: []) == "One" && timed.peekLine(at: 2, translations: []) == "Two")
        #expect(timed.peekLine(at: nil, translations: []) == "♪" && timed.peekLine(at: 1, translations: []) == "♪", "before the first, and a break")
        #expect(timed.peekLine(at: 3, translations: []) == "♪", "another song's index")
        #expect(Lyrics(lines: ["One"]).peekLine(at: 0, translations: []) == nil, "untimed")
        #expect(timed.peekLine(at: 0, translations: ["Un", "", ""]) == "Un")
        #expect(timed.peekLine(at: 2, translations: ["Un", "", ""]) == "Two", "a line left untranslated")
        #expect(timed.peekLine(at: 2, translations: ["Un"]) == "Two", "another song's translations")
    }

    @Test func readsSyncedLinesWithTheirStarts() throws {
        let json = try timed(#"""
            {"lyricLine":"One","cueRange":{"startTimeMilliseconds":"1500","endTimeMilliseconds":"3000","metadata":{"id":"1"}}},
            {"lyricLine":"Two","cueRange":{"startTimeMilliseconds":"3000","endTimeMilliseconds":"4000"}}
            """#)
        #expect(Lyrics(timed: json) == Lyrics(lines: ["One", "Two"], starts: [1.5, 3.0], ends: [3, 4], source: "Source: Musixmatch"))
    }

    @Test func untimedLinesHaveNoStarts() throws {
        let lyrics = try #require(Lyrics(timed: timed(#"{"lyricLine":"One"},{"lyricLine":"Two","cueRange":{"startTimeMilliseconds":"3000"}}"#)))
        #expect(lyrics.lines == ["One", "Two"])
        #expect(lyrics.starts.isEmpty, "synced only when every line is")
        #expect(lyrics.ends.isEmpty)
    }

    @Test func endsAreKeptOnlyWhenEveryLineHasOne() throws {
        let lyrics = try #require(Lyrics(timed: timed(#"""
            {"lyricLine":"One","cueRange":{"startTimeMilliseconds":"1500","endTimeMilliseconds":"3000"}},
            {"lyricLine":"Two","cueRange":{"startTimeMilliseconds":"3000"}}
            """#)))
        #expect(lyrics.starts == [1.5, 3])
        #expect(lyrics.ends.isEmpty)
    }

    @Test func otherShapesAreNone() throws {
        #expect(Lyrics(timed: try timed("")) == nil, "no lines")
        #expect(Lyrics(timed: try json(#"{"contents":{"sectionListRenderer":{}}}"#)) == nil)
    }

    @Test func readsPlainLyrics() throws {
        let lyrics = try #require(try Lyrics(plain: json(#"""
            {"contents":{"sectionListRenderer":{"contents":[{"musicDescriptionShelfRenderer":{
              "description":{"runs":[{"text":"One\r\nTwo\n\nThree\n"}]},"footer":{"runs":[{"text":"Source: LyricFind"}]}}}]}}}
            """#)))
        #expect(lyrics == Lyrics(lines: ["One", "Two", "", "Three"], source: "Source: LyricFind"))
        #expect(!lyrics.isSynced)
    }

    @Test func aMessageIsNoLyrics() throws {
        let message = try json(#"{"contents":{"messageRenderer":{"text":{"runs":[{"text":"Lyrics not available"}]}}}}"#)
        #expect(try Lyrics(plain: message) == nil)
        #expect(throws: YTMError.self) { try Lyrics(plain: json(#"{"contents":{"sectionListRenderer":{"contents":[]}}}"#)) }
    }

    @Test func splitsLinesAsRust() {
        #expect(Lyrics.lines("") == [])
        #expect(Lyrics.lines("a") == ["a"])
        #expect(Lyrics.lines("a\n\n") == ["a", ""])
        #expect(Lyrics.lines("a\r\nb") == ["a", "b"])
    }

    @Test(.timeLimit(.minutes(1))) func waveTwoCancelsSlowerPeersOnceCleanBestMatchArrives() async throws {
        let track = Track(id: "v1", title: "Song", artists: [ArtistRef(id: nil, name: "Band")], duration: 200)
        let sharedLines = ["Alpha one two three", "Beta four five six", "Gamma seven eight nine"]
        let own = Lyrics(lines: sharedLines, starts: [1, 2, 3])
        let wordSpans = sharedLines.enumerated().map { idx, line in
            [Lyrics.Word(text: line, start: Double(idx + 1), end: Double(idx + 2))]
        }
        let cleanLrcRed = Lyrics(lines: sharedLines, starts: [1, 2, 3], words: wordSpans, source: LrcRed.source)
        let cleanKuGou = Lyrics(lines: sharedLines, starts: [1, 2, 3], words: wordSpans, source: KuGou.source)
        let cleanLRCLIB = Lyrics(lines: sharedLines, starts: [1, 2, 3], source: LyricsSource.lrclib.credit)

        final class CancelledSources: Sendable {
            let set = Mutex(Set<LyricsSource>())
            func mark(_ source: LyricsSource) { set.withLock { _ = $0.insert(source) } }
            func snapshot() -> Set<LyricsSource> { set.withLock(\.self) }
            // Stands in for a slow site and notes whether the winner cut it short
            func stall(_ source: LyricsSource) async -> Lyrics? {
                try? await Task.sleep(for: .seconds(30))
                if Task.isCancelled { mark(source) }
                return nil
            }
        }

        // Case 1: clean lrc.red word-synced cancels slow KuGou immediately
        let case1Cancelled = CancelledSources()
        let fullPlan = YTMusic.WaveTwoPlan(kugou: true, lrclib: false, lrcRed: true, netease: false)
        let case1 = try await YTMusic.runWaveTwo(for: track, plan: fullPlan, excluding: [], own: own, checked: Lyrics.checking(against: own)) { source, _ in
            if source == .lrcRed { return cleanLrcRed }
            return await case1Cancelled.stall(source)
        }
        #expect(case1.apple == [cleanLrcRed] && case1.others.isEmpty)
        #expect(case1Cancelled.snapshot() == [.kugou])

        // Case 2: censored lrc.red waits for KuGou as a potential uncensoring donor
        let censoredLines = ["What the f**k one two", "Beta four five six", "Gamma seven eight nine"]
        let censoredLrcRed = Lyrics(lines: censoredLines, starts: [1, 2, 3], words: wordSpans, source: LrcRed.source)
        let censoredOwn = Lyrics(lines: censoredLines, starts: [1, 2, 3])
        let uncensoredLines = ["What the fuck one two", "Beta four five six", "Gamma seven eight nine"]
        let donorKuGou = Lyrics(lines: uncensoredLines, starts: [1, 2, 3], source: KuGou.source)
        #expect(censoredLrcRed.hasCensoredWords)
        #expect(!cleanLrcRed.hasCensoredWords)
        let case2 = try await YTMusic.runWaveTwo(for: track, plan: fullPlan, excluding: [], own: censoredOwn, checked: Lyrics.checking(against: censoredOwn)) { source, _ in
            if source == .lrcRed { return censoredLrcRed }
            try? await Task.sleep(for: .milliseconds(20))
            return donorKuGou
        }
        #expect(case2.apple == [censoredLrcRed] && case2.others == [donorKuGou])

        // Case 3: without lrc.red planned, clean KuGou word-synced cancels slow line providers
        let case3Cancelled = CancelledSources()
        let kugouPlan = YTMusic.WaveTwoPlan(kugou: true, lrclib: true, lrcRed: false, netease: true)
        let case3 = try await YTMusic.runWaveTwo(for: track, plan: kugouPlan, excluding: [], own: own, checked: Lyrics.checking(against: own)) { source, _ in
            if source == .kugou { return cleanKuGou }
            return await case3Cancelled.stall(source)
        }
        #expect(case3.others == [cleanKuGou])
        #expect(case3Cancelled.snapshot() == [.lrclib, .netease])

        // Case 4: with only line-synced providers planned, clean synced LRCLIB cancels slow NetEase
        let case4Cancelled = CancelledSources()
        let linePlan = YTMusic.WaveTwoPlan(kugou: false, lrclib: true, lrcRed: false, netease: true)
        let case4 = try await YTMusic.runWaveTwo(for: track, plan: linePlan, excluding: [], own: nil, checked: Lyrics.checking(against: nil)) { source, _ in
            if source == .lrclib { return cleanLRCLIB }
            return await case4Cancelled.stall(source)
        }
        #expect(case4.others == [cleanLRCLIB])
        #expect(case4Cancelled.snapshot() == [.netease])

        // Case 5: fast clean NetEase must never cancel still-pending LRCLIB
        let cleanNetEase = Lyrics(lines: sharedLines, starts: [1, 2, 3], source: NetEase.source)
        let case5Cancelled = CancelledSources()
        let case5 = try await YTMusic.runWaveTwo(for: track, plan: linePlan, excluding: [], own: nil, checked: Lyrics.checking(against: nil)) { source, _ in
            if source == .netease { return cleanNetEase }
            try? await Task.sleep(for: .milliseconds(25))
            if Task.isCancelled { case5Cancelled.mark(source) }
            return cleanLRCLIB
        }
        #expect(case5Cancelled.snapshot().isEmpty, "NetEase never cancels LRCLIB")
        #expect(case5.others == [cleanLRCLIB, cleanNetEase])
        #expect(Lyrics.chosen(youtube: nil, apple: case5.apple, others: case5.others) == cleanLRCLIB)

        // Case 6: censored word-synced lrc.red keeps later peers alive as uncensoring donors even if KuGou is clean
        let cleanKuGouCensoredOwn = Lyrics(lines: uncensoredLines, starts: [1, 2, 3], words: wordSpans, source: KuGou.source)
        let donorLRCLIB = Lyrics(lines: uncensoredLines, starts: [1, 2, 3], source: LyricsSource.lrclib.credit)
        let case6Cancelled = CancelledSources()
        let donorPlan = YTMusic.WaveTwoPlan(kugou: true, lrclib: true, lrcRed: true, netease: false)
        let case6 = try await YTMusic.runWaveTwo(for: track, plan: donorPlan, excluding: [], own: censoredOwn, checked: Lyrics.checking(against: censoredOwn)) { source, _ in
            switch source {
            case .lrcRed:
                return censoredLrcRed
            case .kugou:
                try? await Task.sleep(for: .milliseconds(10))
                return cleanKuGouCensoredOwn
            case .lrclib:
                try? await Task.sleep(for: .milliseconds(30))
                if Task.isCancelled { case6Cancelled.mark(source) }
                return donorLRCLIB
            default:
                return nil
            }
        }
        #expect(case6Cancelled.snapshot().isEmpty, "censored lrc.red winner preserves remaining donors")
        #expect(case6.apple == [censoredLrcRed] && case6.others == [cleanKuGouCensoredOwn, donorLRCLIB])
    }

    @Test func captionsRequestUsesHTTP3AndCachesHitsAndMissesButNotFailures() async throws {
        let url = try #require(URL(string: "https://www.youtube.com/api/timedtext?v=abc&lang=en&fmt=json3"))
        #expect(YTMusic.captionRequest(for: url).assumesHTTP3Capable)

        let api = YTMusic(auth: GoogleAuth(persists: false))
        let captionLyrics = Lyrics(lines: ["Hello"], starts: [1], source: LyricsSource.captions.credit)
        final class Counter: Sendable {
            let count = Mutex(0)
            func bump() -> Int { count.withLock { $0 += 1; return $0 } }
            var value: Int { count.withLock(\.self) }
        }

        // Hit is cached per (videoId, language)
        let hitCounter = Counter()
        let firstHit = await api.youtubeCaptions(videoId: "vidHit", language: "en") {
            _ = hitCounter.bump()
            return captionLyrics
        }
        let secondHit = await api.youtubeCaptions(videoId: "vidHit", language: "en") {
            _ = hitCounter.bump()
            return nil
        }
        #expect(firstHit == captionLyrics && secondHit == captionLyrics)
        #expect(hitCounter.value == 1)

        // Genuine miss is cached too
        let missCounter = Counter()
        let firstMiss = await api.youtubeCaptions(videoId: "vidMiss", language: "en") {
            _ = missCounter.bump()
            return nil
        }
        let secondMiss = await api.youtubeCaptions(videoId: "vidMiss", language: "en") {
            _ = missCounter.bump()
            return captionLyrics
        }
        #expect(firstMiss == nil && secondMiss == nil)
        #expect(missCounter.value == 1)

        // Different language misses cache and fetches separately
        let otherLang = await api.youtubeCaptions(videoId: "vidMiss", language: "ja") {
            _ = missCounter.bump()
            return captionLyrics
        }
        #expect(otherLang == captionLyrics && missCounter.value == 2)

        // Network failure is never cached
        let errCounter = Counter()
        let failed = await api.youtubeCaptions(videoId: "vidErr", language: "en") {
            if errCounter.bump() == 1 { throw YTMError.offline }
            return captionLyrics
        }
        let retried = await api.youtubeCaptions(videoId: "vidErr", language: "en") {
            if errCounter.bump() == 1 { throw YTMError.offline }
            return captionLyrics
        }
        #expect(failed == nil && retried == captionLyrics && errCounter.value == 2)

        // Oversized caption replies return once without staying in cache
        let huge = Lyrics(lines: [String(repeating: "A", count: 150_000)], starts: [1], source: LyricsSource.captions.credit)
        let hugeCounter = Counter()
        let firstHuge = await api.youtubeCaptions(videoId: "vidHuge", language: "en") {
            _ = hugeCounter.bump()
            return huge
        }
        let secondHuge = await api.youtubeCaptions(videoId: "vidHuge", language: "en") {
            _ = hugeCounter.bump()
            return captionLyrics
        }
        #expect(firstHuge == huge && secondHuge == captionLyrics && hugeCounter.value == 2)
    }
}
