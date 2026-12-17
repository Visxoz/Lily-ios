import Foundation
import Testing
@testable import YTMCore

@Suite struct LyricsHubStreamTests {
    private let lineTimed = #"<tt xmlns="http://www.w3.org/ns/ttml"><body><div><p begin="1.0" end="2.0">Alpha</p></div></body></tt>"#
    private let wordTimed = #"<tt xmlns="http://www.w3.org/ns/ttml"><body><div><p begin="1.0" end="2.0"><span begin="1.0" end="1.5">Al</span><span begin="1.5" end="2.0">pha</span></p></div></body></tt>"#

    private func data(_ provider: String, _ results: [String: String]) throws -> String {
        "data: " + String(decoding: try JSONSerialization.data(withJSONObject: ["provider": provider, "results": results]), as: UTF8.self)
    }

    private func event(_ provider: String, _ results: [String: String]) throws -> [UInt8] {
        Array("event: provider\r\n\(try data(provider, results))\r\n\r\n".utf8)
    }

    @Test func stopsOnceNothingToComeCouldBeChosen() async throws {
        #expect(TTML.lyrics(Data(wordTimed.utf8), source: "")?.isWordSynced == true)
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        for byte in try event("binimum", ["lyrics": lineTimed]) + event("golyrics", [:]) + event("spicy", ["lyrics": wordTimed]) {
            continuation.yield(Data([byte]))
        }
        // The answer stays open, as the slowest sites' would.
        let found = await LyricsSite.within(.seconds(5)) { await LyricsHub.found(streamingChunks: stream) }
        continuation.finish()
        #expect(found?.apple.map(\.source) == ["Source: Spicy Lyrics", "Source: lrc.red"])
        #expect(found?.answered == ["binimum", "golyrics", "spicy"])
    }

    @Test func readsOnWhileABetterSiteMayAnswer() async throws {
        let golyrics = String(decoding: try JSONSerialization.data(withJSONObject: ["ttml": wordTimed]), as: UTF8.self)
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        continuation.yield(Data(try event("spicy", ["lyrics": wordTimed]) + event("golyrics", ["lyrics": golyrics])))
        continuation.finish()
        let found = await LyricsHub.found(streamingChunks: stream)
        #expect(found.apple.map(\.source) == ["Source: Better Lyrics", "Source: Spicy Lyrics"])
    }

    @Test func readsPastWhatWouldBeChosenUntilTheSitesAwaitedAnswer() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        let events = try event("spicy", ["lyrics": wordTimed]) + event("golyrics", [:]) + event("kugou", ["lyrics": "[00:01.00]Alpha"])
        continuation.yield(Data(events))
        // Left open, as the slowest sites' would be
        let found = await LyricsSite.within(.seconds(5)) { await LyricsHub.found(streamingChunks: stream, awaiting: ["kugou"]) }
        continuation.finish()
        #expect(found.map { Set($0.byProvider.keys) } == ["spicy", "kugou"])
    }

    @Test func recognisesEverySplitOfAMultilineEventIncludingTheLastUnterminatedLine() {
        let text = ": keep-alive\r\n\r\ndata:\t{\"provider\":\"kugou\",\r\ndata: \"results\":{\"lyrics\":\"[00:01.00]Łódź 🎵\"}}"
        let bytes = Data(text.utf8)
        for split in bytes.startIndex...bytes.endIndex {
            var events = LyricsHub.Events()
            _ = events.feed(bytes[..<split], awaiting: nil)
            _ = events.feed(bytes[split...], awaiting: nil)
            #expect(events.answered.isEmpty)
            events.finish()
            #expect(events.found.others.first?.lines == ["Łódź 🎵"])
        }
    }

    @Test func aStallKeepsWhatCame() async throws {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        continuation.yield(Data(try event("kugou", ["lyrics": "[00:01.00]Alpha"])))
        continuation.yield(Data("data: {\"provi".utf8))
        continuation.finish(throwing: URLError(.timedOut))
        let found = await LyricsHub.found(streamingChunks: stream)
        #expect(found.others.map(\.source) == ["Source: KuGou"])
        #expect(found.answered == ["kugou"])
    }

    @Test func settlesOnOtherSitesWordTimingOnceAppleMusicsKindHasNone() throws {
        var events = LyricsHub.Events()
        try events.read(data("qq", ["lyrics": #"<QrcInfos><Lyric_1 LyricContent="[1000,1000]Alpha(1000,1000)"/></QrcInfos>"#]))
        for provider in ["golyrics", "spicy"] {
            try events.read(data(provider, [:]))
            #expect(!events.isSettled, "a site ranked above QQ may still come")
        }
        try events.read(data("binimum", ["lyrics": lineTimed]))
        #expect(events.isSettled, "KuGou's and LRCLIB's rank below QQ's")
    }

    @Test func hubsBinimumCountsAsLrcRedOnlyWhereSearchedAlike() throws {
        let track = { (title: String, artists: [String]) in
            Track(id: "v", title: title, artists: artists.map { ArtistRef(id: nil, name: $0) }, duration: 200)
        }
        let heard = LyricsHub.Found(answered: ["binimum"])
        let ask = { (found: LyricsHub.Found, track: Track) in
            var found = found
            let now = YTMusic.asksLrcRedNow(&found, for: track)
            return (now, found.answered.contains("binimum"))
        }
        let plain = track("Alpha", ["Beta"])
        #expect(ask(heard, plain) == (false, true))
        #expect(ask(LyricsHub.Found(), plain) == (true, false), "lrc.red never answered")
        let lines = try #require(TTML.lyrics(Data(lineTimed.utf8), source: LrcRed.source))
        #expect(ask(LyricsHub.Found(apple: [lines], answered: ["binimum"]), plain) == (false, true), "the same search finds the same lyrics")
        for (title, artists, why) in [
            ("Alpha (feat. Gamma)", ["Beta"], "searched without the credit"),
            ("Alpha", ["Beta", "Gamma"], "searched by the first artist"),
            ("晴天", ["周杰倫"], "searched again in Simplified"),
            ("Alpha", ["Beta - Topic"], "searched without - Topic"),
        ] {
            #expect(ask(heard, track(title, artists)) == (true, false), "\(why)")
        }
        #expect(ask(heard, track("ハレ晴レ", ["周杰倫"])) == (false, true), "kana, so not simplified")
        // Word timing YouTube's may yet reject leaves lrc.red to the late ask
        let words = try #require(TTML.lyrics(Data(wordTimed.utf8), source: "Source: Better Lyrics"))
        #expect(ask(LyricsHub.Found(apple: [words], answered: ["binimum"]), track("Alpha", ["Beta", "Gamma"])) == (false, false))
    }

    @Test func aSlowHubStartsLrcRedAlongside() async throws {
        let track = Track(id: "v", title: "Alpha", artists: [ArtistRef(id: nil, name: "Beta")], duration: 200)
        let lines = try #require(TTML.lyrics(Data(lineTimed.utf8), source: LrcRed.source))
        let words = try #require(TTML.lyrics(Data(wordTimed.utf8), source: "Source: Better Lyrics"))
        let hedged = { (hubs: LyricsHub.Found, lrcRedFirst: Bool) async -> LyricsHub.Found? in
            let (started, starting) = AsyncStream.makeStream(of: Void.self)
            // The hub answers only once lrc.red has started, so this hangs unless it was started early
            return await LyricsSite.within(.seconds(5)) {
                await YTMusic.otherSites(
                    for: track, hedgingAfter: .milliseconds(10),
                    hub: { _, _ in
                        for await _ in started { break }
                        if lrcRedFirst { try? await Task.sleep(for: .milliseconds(100)) }
                        return hubs
                    },
                    lrcRed: { _ in
                        starting.yield()
                        // Else it answers only once cancelled, after the hub
                        if !lrcRedFirst { try? await Task.sleep(for: .seconds(60)) }
                        return lines
                    }
                )
            }
        }
        let slow = await hedged(LyricsHub.Found(), true)
        #expect(slow?.apple.map(\.source) == [LrcRed.source])
        #expect(slow?.answered == ["binimum"])
        let unwanted = await hedged(LyricsHub.Found(apple: [words]), false)
        #expect(unwanted?.apple.map(\.source) == ["Source: Better Lyrics"], "word timing leaves lrc.red to the late ask")
        #expect(unwanted?.answered.isEmpty == true)
        let early = await hedged(LyricsHub.Found(apple: [words]), true)
        #expect(early?.apple.map(\.source) == ["Source: Better Lyrics", LrcRed.source], "an answer in already is kept, the hub's first")
        #expect(early?.answered == ["binimum"], "so it isn't asked again")
        // A hub with nothing asks lrc.red at once rather than waiting out the delay
        let quick = await LyricsSite.within(.seconds(5)) {
            await YTMusic.otherSites(for: track, hedgingAfter: .seconds(60), hub: { _, _ in nil }, lrcRed: { _ in lines })
        }
        #expect(quick?.apple.map(\.source) == [LrcRed.source])
        // Reported wrong, lrc.red is never asked, even by a slow hub, and the hub is told to drop its copy
        let skipped = await LyricsSite.within(.seconds(5)) {
            await YTMusic.otherSites(
                for: track, excluding: [.lrcRed], hedgingAfter: .milliseconds(10),
                hub: { _, ignored in
                    #expect(ignored == ["binimum"])
                    try? await Task.sleep(for: .milliseconds(100))
                    return LyricsHub.Found()
                },
                lrcRed: { _ in
                    Issue.record("lrc.red was asked")
                    return lines
                }
            )
        }
        #expect(skipped?.apple.isEmpty == true)
        #expect(skipped?.answered == ["binimum"])
    }

    @Test func aSiteReportedWrongDoesNotSettleTheStream() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        continuation.yield(Data(try event("golyrics", ["lyrics": wordTimed]) + event("spicy", ["lyrics": wordTimed])))
        // Left open, so it returns only if Spicy's settles it
        let found = await LyricsSite.within(.seconds(5)) { await LyricsHub.found(streamingChunks: stream, ignoring: ["golyrics"]) }
        continuation.finish()
        #expect(found?.apple.map(\.source) == ["Source: Spicy Lyrics"])
        #expect(found?.answered == ["golyrics", "spicy"])
    }

    @Test func aReportedSiteNeverHoldsUpTheNextSitesWordTiming() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        continuation.yield(Data(try event("spicy", ["lyrics": wordTimed])))
        let found = await LyricsSite.within(.seconds(5)) {
            await LyricsHub.found(streamingChunks: stream, ignoring: ["golyrics"])
        }
        continuation.finish()
        #expect(found?.apple.first?.isWordSynced == true)
        #expect(found?.answered == ["spicy"])
    }

    @Test func everySiteHasAnsweredEvenWhenTheStreamStaysOpen() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        let sites = ["golyrics", "spicy", "binimum", "qq", "kugou", "lrclib"]
        for site in sites {
            continuation.yield(Data(try event(site, site == "spicy" ? ["lyrics": lineTimed] : [:])))
        }
        let found = await LyricsSite.within(.seconds(5)) { await LyricsHub.found(streamingChunks: stream) }
        continuation.finish()
        #expect(found?.answered == Set(sites))
        #expect(found?.apple.first?.isSynced == true && found?.apple.first?.isWordSynced == false)
    }

    @Test func lineSyncedLyricsDoNotSettleTheStream() throws {
        var events = LyricsHub.Events()
        try events.read(data("golyrics", [:]))
        try events.read(data("spicy", ["lyrics": lineTimed]))
        #expect(!events.isSettled, "a site ranked below may still have word timing")
    }

    @Test func deadlineReturnsProvidersAlreadyReceivedFromATricklingStream() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        continuation.yield(Data(try event("kugou", ["lyrics": "[00:01.00]Alpha"])))
        let clock = ContinuousClock()
        let started = clock.now
        let found = await LyricsHub.found(streamingChunks: stream, deadline: .milliseconds(50))
        continuation.finish()
        #expect(clock.now - started < .seconds(2), "deadline ends a stalled SSE stream promptly")
        #expect(found.others.map(\.source) == [KuGou.source])
        #expect(found.answered == ["kugou"])
    }

    @Test func hubCacheReusesSatisfiedAnswersMergesNewProvidersAndExpires() throws {
        let cache = LyricsHub.Cache(limit: 2, lifetime: .seconds(120))
        let track = Track(
            id: "v1", title: "Alpha", artists: [ArtistRef(id: nil, name: "Beta")],
            album: AlbumRef(id: "a1", name: "Record"), duration: 200
        )
        let key = LyricsHub.CacheKey(track)
        let goWords = try #require(TTML.lyrics(Data(wordTimed.utf8), source: LyricsSource.betterLyrics.credit))
        let spicyWords = try #require(TTML.lyrics(Data(wordTimed.utf8), source: LyricsSource.spicyLyrics.credit))
        let lrcLines = Lyrics(lines: ["Alpha"], starts: [1], source: LyricsSource.lrclib.credit)
        let start = ContinuousClock.now

        // Empty answers are never cached
        cache.store(LyricsHub.Found(), for: key, now: start)
        #expect(cache.value(for: key, now: start) == nil)

        // Word-synced golyrics and spicy answers serve both the default read and a wrong-source report that ignores golyrics
        let first = LyricsHub.Found(
            apple: [goWords, spicyWords], answered: ["golyrics", "spicy"],
            byProvider: ["golyrics": goWords, "spicy": spicyWords]
        )
        cache.store(first, for: key, now: start)
        #expect(cache.value(for: key, now: start + .seconds(30)) == first)

        let reported = try #require(cache.value(for: key, ignoring: ["golyrics"], now: start + .seconds(30)))
        #expect(reported.apple == [spicyWords])
        #expect(reported.byProvider["golyrics"] == nil)

        // Source picker needing lrclib misses until merged, then hits on later opens
        #expect(cache.value(for: key, awaiting: ["golyrics", "spicy", "lrclib"], now: start + .seconds(30)) == nil)
        let pickerFetch = LyricsHub.Found(
            others: [lrcLines], answered: ["lrclib", "kugou"], byProvider: ["lrclib": lrcLines]
        )
        cache.store(pickerFetch, for: key, now: start + .seconds(40))
        let merged = try #require(cache.value(for: key, awaiting: ["golyrics", "spicy", "lrclib", "kugou"], now: start + .seconds(50)))
        #expect(merged.byProvider["golyrics"] == goWords && merged.byProvider["lrclib"] == lrcLines)

        // An ignored provider is not recorded as answered for later non-ignoring callers
        let otherKey = LyricsHub.CacheKey(Track(id: "v2", title: "Two", artists: [ArtistRef(id: nil, name: "Band")], duration: 180))
        cache.store(
            LyricsHub.Found(apple: [spicyWords], answered: ["golyrics", "spicy"], byProvider: ["spicy": spicyWords]),
            for: otherKey, ignoring: ["golyrics"], now: start
        )
        #expect(cache.value(for: otherKey, ignoring: ["golyrics"], now: start)?.apple == [spicyWords])
        #expect(cache.value(for: otherKey, now: start) == nil, "golyrics was ignored so still unasked")

        // Expires after 120s and respects LRU limit
        #expect(cache.value(for: key, now: start + .seconds(161)) == nil)
        let thirdKey = LyricsHub.CacheKey(Track(id: "v3", title: "Three", artists: [ArtistRef(id: nil, name: "Band")], duration: 150))
        cache.store(first, for: key, now: start)
        cache.store(first, for: otherKey, now: start)
        cache.store(first, for: thirdKey, now: start)
        #expect(cache.value(for: key, now: start) == nil, "oldest entry evicted at limit")
        #expect(cache.value(for: thirdKey, now: start) != nil)
    }
}

private extension LyricsHub.Events {
    mutating func read(_ event: String) {
        _ = feed(Data((event + "\n\n").utf8), awaiting: nil)
    }
}
