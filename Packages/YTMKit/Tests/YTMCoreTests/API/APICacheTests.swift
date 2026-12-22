import Foundation
import Testing
@testable import YTMCore

@Suite struct APICacheTests {
    @Test func lruEvictsLeastRecentlyUsedAndKeepsStoredNilValues() {
        var cache = LRUCache<String, String?>(limit: 2)
        #expect(cache.value(for: "a") == nil, "uncached returns outer nil")
        cache.set(nil, for: "a")
        cache.set("v2", for: "b")
        // Touching a promotes it past b
        let hitA = cache.value(for: "a")
        #expect(hitA != nil && hitA == .some(nil), "cached nil miss stays distinguishable from uncached")
        cache.set("v3", for: "c")
        #expect(cache.count == 2)
        #expect(cache.value(for: "b") == nil, "b was least recently used")
        #expect(cache.value(for: "a") == .some(nil))
        #expect(cache.value(for: "c") == .some("v3"))
        cache.remove("a")
        #expect(cache.value(for: "a") == nil && cache.count == 1)
        cache.removeAll()
        #expect(cache.count == 0)
    }

    @Test func apiCacheScopesByLocaleNormalisesQueriesAndExpiresSearchShelves() {
        let api = YTMusic(auth: GoogleAuth(persists: false))
        let cache = api.apiCache
        let en = ContentLocale(language: "en", region: "GB")
        let ja = ContentLocale(language: "ja", region: "JP")

        cache.storeTabIds(lyrics: "MPLYt_1", related: "MPTRt_1", for: "v1")
        cache.storeTabIds(lyrics: nil, related: nil, for: "v2")
        #expect(cache.lyricsBrowseId(for: "v1") == .some("MPLYt_1"))
        #expect(cache.relatedBrowseId(for: "v1") == .some("MPTRt_1"))
        #expect(cache.lyricsBrowseId(for: "v2") == .some(nil))
        #expect(cache.relatedBrowseId(for: "v2") == .some(nil))
        #expect(cache.lyricsBrowseId(for: "v3") == nil)
        #expect(cache.relatedBrowseId(for: "v3") == nil)
        cache.related.store([], for: APICache.localeKey("MPTRt_1", en))
        #expect(cache.related.cached(APICache.localeKey("MPTRt_1", en)) == [])
        #expect(cache.related.cached(APICache.localeKey("MPTRt_1", ja)) == nil)

        let synced = Lyrics(lines: ["One"], starts: [1], ends: [2])
        cache.storeTimedLyrics(synced, for: "MPLYt_1")
        cache.storeTimedLyrics(nil, for: "MPLYt_none")
        #expect(cache.timedLyrics(for: "MPLYt_1") == .some(synced))
        #expect(cache.timedLyrics(for: "MPLYt_none") == .some(nil))

        cache.credits.store([Credit(role: "Written by", names: ["A"])], for: APICache.localeKey("v1", en))
        #expect(cache.credits.cached(APICache.localeKey("v1", en))?.first?.role == "Written by")
        #expect(cache.credits.cached(APICache.localeKey("v1", ja)) == nil)

        cache.suggestions.store(["daft punk"], for: APICache.localeKey(SearchShelfKey.normalise("  Daft Pu "), en))
        #expect(cache.suggestions.cached(APICache.localeKey("daft pu", en)) == ["daft punk"])
        #expect(cache.suggestions.cached(APICache.localeKey("daft pu", ja)) == nil)

        let start = ContinuousClock.now
        let chip = Page(sections: [.cards(CardSection(title: "", cards: [Card(kind: .album, id: "MPREb1", title: "RAM")], layout: .grid))], more: .search(token: "T1", stepsLeft: 50))
        cache.searchShelves.store(chip, for: SearchShelfKey(query: " Daft Punk ", kind: .albums, locale: en), now: start)
        #expect(cache.searchShelves.cached(SearchShelfKey(query: "daft punk", kind: .albums, locale: en), now: start + .seconds(60)) == chip)
        #expect(cache.searchShelves.cached(SearchShelfKey(query: "daft punk", kind: .songs, locale: en), now: start) == nil)
        #expect(cache.searchShelves.cached(SearchShelfKey(query: "daft punk", kind: .albums, locale: ja), now: start) == nil)
        #expect(cache.searchShelves.cached(SearchShelfKey(query: "daft punk", kind: .albums, locale: en), now: start + APICache.searchShelfTTL) == nil, "expired after 5 minutes")

        api.clearAccountState()
        #expect(api.apiCache.lyricsBrowseId(for: "v1") == nil)
        #expect(api.apiCache.relatedBrowseId(for: "v1") == nil)
        #expect(api.apiCache.related.cached(APICache.localeKey("MPTRt_1", en)) == nil)
        #expect(api.apiCache.suggestions.cached(APICache.localeKey("daft pu", en)) == nil)
    }

    @Test func localeAndAccountInvalidationClearAPICacheSynchronously() {
        let dir = URL.temporaryDirectory.appending(path: "ytm-locale-clear-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let api = YTMusic(auth: GoogleAuth(persists: false), store: FileStore(directory: dir), pages: PageStore(directory: dir.appending(path: "pages")))
        _ = api.setContentLocale(language: "en", region: "GB")
        api.apiCache.storeTabIds(lyrics: "MPLYt_1", related: nil, for: "v1")

        let unchanged = api.setContentLocale(language: "en", region: "GB")
        #expect(!unchanged.language && !unchanged.region)
        #expect(api.apiCache.lyricsBrowseId(for: "v1") == .some("MPLYt_1"), "unchanged locale keeps cache")

        let changed = api.setContentLocale(language: "ja", region: "GB")
        #expect(changed.language && !changed.region)
        #expect(api.apiCache.lyricsBrowseId(for: "v1") == nil, "locale change clears cache synchronously")

        api.apiCache.storeTabIds(lyrics: "MPLYt_2", related: nil, for: "v2")
        api.forgetSavedContentPages()
        #expect(api.apiCache.lyricsBrowseId(for: "v2") == nil, "account reset clears cache synchronously")
    }

    @Test func searchChipPageHitsAPICacheWithoutNetwork() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-search-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let api = YTMusic(auth: GoogleAuth(persists: false), store: FileStore(directory: dir), pages: PageStore(directory: dir.appending(path: "pages")))
        let locale = api.innerTube.currentLocale()
        let shelf = try json(#"{"continuations":[{"nextContinuationData":{"continuation":"NEXT_TOKEN"}}]}"#)
        let carousel = Section.cards(CardSection(title: "Albums", cards: [Card(kind: .album, id: "MPREb1", title: "Discovery")], layout: .carousel, more: .search("x")))
        let chip = YTMusic.chipPage(for: carousel, shelf: shelf)
        guard case .cards(let grid)? = chip.sections.first else {
            Issue.record("expected card grid section")
            return
        }
        #expect(grid.title.isEmpty && grid.layout == .grid && grid.more == nil)
        #expect(chip.more == .search(token: "NEXT_TOKEN", stepsLeft: 50))

        api.apiCache.searchShelves.store(chip, for: SearchShelfKey(query: "Daft Punk", kind: .albums, locale: locale))
        let loaded = try await api.page(.search("daft punk", .albums))
        #expect(loaded == chip, "filter chip returns immediately from APICache")
    }

    @Test func lyricsCoalescesBrowseIdAndTimedLyricsAndSkipsWaveTwoWordsWhenUnwanted() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-lyrics-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let api = YTMusic(auth: GoogleAuth(persists: false), store: FileStore(directory: dir), pages: PageStore(directory: dir.appending(path: "pages")))

        api.apiCache.storeTabIds(lyrics: "MPLYt_cached", related: nil, for: "song1234567")
        api.apiCache.storeTabIds(lyrics: nil, related: nil, for: "none1234567")
        #expect(try await api.lyricsBrowseId("song1234567") == "MPLYt_cached")
        #expect(try await api.lyricsBrowseId("none1234567") == nil)
        #expect(try await api.related(videoId: "none1234567").isEmpty, "no Related tab asks nothing")
        api.apiCache.storeTabIds(lyrics: nil, related: "MPTRt_cached", for: "rel12345678")
        api.apiCache.related.store([], for: APICache.localeKey("MPTRt_cached", api.innerTube.currentLocale()))
        #expect(try await api.related(videoId: "rel12345678").isEmpty, "a cached Related tab asks nothing")

        let timed = Lyrics(lines: ["Hello world"], starts: [2.0], ends: [5.0], source: "Source: Musixmatch")
        api.apiCache.storeTimedLyrics(timed, for: "MPLYt_cached")
        #expect(try await api.sung(videoId: "song1234567") == [2.0..<5.0], "reuses cached browseId and timedLyrics")

        let plainResponse = try json(#"""
        {"contents":{"sectionListRenderer":{"contents":[{"musicDescriptionShelfRenderer":{
          "description":{"runs":[{"text":"Line one\nLine two"}]},"footer":{"runs":[{"text":"Source: LyricFind"}]}}}]}}}
        """#)
        #expect(YTMusic.parseAndroidLyrics(plainResponse) == .resolved(Lyrics(lines: ["Line one", "Line two"], source: "Source: LyricFind")))
        let unavailable = try json(#"{"contents":{"messageRenderer":{"text":{"runs":[{"text":"Lyrics not available"}]}}}}"#)
        #expect(YTMusic.parseAndroidLyrics(unavailable) == .resolved(nil))
        #expect(YTMusic.parseAndroidLyrics(try json("{}")) == .unresolved)

        let lengthNext = try json(#"""
        {"contents":{"singleColumnMusicWatchNextResultsRenderer":{"tabbedRenderer":{"watchNextTabbedResultsRenderer":{"tabs":[
          {"tabRenderer":{"content":{"musicQueueRenderer":{"content":{"playlistPanelRenderer":{"contents":[
            {"playlistPanelVideoWrapperRenderer":{"primaryRenderer":{"playlistPanelVideoRenderer":{"videoId":"v1","lengthText":{"runs":[{"text":"3:22"}]}}}}}
          ]}}}}}}
        ]}}}}}
        """#)
        #expect(YTMusic.queueLength(in: lengthNext, videoId: "v1") == 202, "parses length without requiring title")

        let track = Track(id: "song1234567", title: "Hello", artists: [ArtistRef(id: nil, name: "Band")], duration: 200)
        let wordUpgrade = YTMusic.waveTwoPlan(for: track, own: timed, agreed: [], answered: [])
        #expect(wordUpgrade.kugou && !wordUpgrade.lrclib && wordUpgrade.lrcRed && !wordUpgrade.netease)
        let afterMiss = YTMusic.waveTwoPlan(for: track, own: nil, agreed: [], answered: ["lrclib"])
        #expect(afterMiss.netease, "the hub never asks NetEase")
        #expect(!afterMiss.lrclib, "the hub already tried the same names")

        var hubLines = LyricsHub.Found(others: [Lyrics(lines: ["A"], starts: [1], source: "Source: LRCLIB")], answered: ["lrclib"])
        #expect(YTMusic.asksLrcRedNow(&hubLines, for: track))

        // lyricsSources reuses hub events for binimum/lrclib on exact names while keeping KuGou direct
        let hubFull = LyricsHub.Found(
            answered: ["golyrics", "binimum", "kugou", "lrclib"],
            byProvider: [
                "binimum": Lyrics(lines: ["A"], starts: [1], source: LrcRed.source),
                "kugou": Lyrics(lines: ["A"], starts: [1], source: KuGou.source),
            ]
        )
        let found: [LyricsSource: Lyrics] = [.lrcRed: timed, .kugou: timed]
        // NetEase isn't on the hub, so it's always asked directly
        #expect(YTMusic.missingDirectSources(requested: Set(LyricsSource.allCases), found: found, hub: hubFull, for: track) == [.netease])
        #expect(YTMusic.missingDirectSources(requested: Set(LyricsSource.allCases), found: [.lrcRed: timed], hub: hubFull, for: track) == [.kugou, .netease])
        #expect(
            YTMusic.missingDirectSources(requested: Set(LyricsSource.allCases), found: [:], hub: nil, for: track) == [.lrcRed, .kugou, .lrclib, .netease]
        )
    }

    @Test(.timeLimit(.minutes(1))) func lyricsSourcesKeepsDirectKuGouKRCAndRetriesCleanedLRCLIB() async {
        let plainTrack = Track(id: "song1234567", title: "Hello", artists: [ArtistRef(id: nil, name: "Band")], duration: 200)
        let featuredTrack = Track(id: "song1234567", title: "Hello (feat. Guest)", artists: [ArtistRef(id: nil, name: "Band")], duration: 200)
        let multiArtistTrack = Track(id: "song1234567", title: "Hello", artists: [ArtistRef(id: nil, name: "Band"), ArtistRef(id: nil, name: "Guest")], duration: 200)
        let topicTrack = Track(id: "song1234567", title: "Hello", artists: [ArtistRef(id: nil, name: "Band - Topic")], duration: 200)

        let hubKuGou = Lyrics(lines: ["Alpha"], starts: [1], source: KuGou.source)
        let directKuGou = Lyrics(
            lines: ["Alpha"], starts: [1],
            words: [[Lyrics.Word(text: "Alpha", start: 1, end: 2)]],
            source: KuGou.source
        )
        let directLRCLIB = Lyrics(lines: ["Alpha"], starts: [1], source: LyricsSource.lrclib.credit)
        let hubWithKuGou = LyricsHub.Found(
            answered: ["golyrics", "spicy", "qq", "binimum", "kugou", "lrclib"],
            byProvider: ["kugou": hubKuGou]
        )

        // Direct KuGou runs in parallel with the hub and keeps word-synced KRC over the hub's line-synced LRC
        let kugouStarted = CallGate()
        let askedLRCLIB = CallGate()
        await askedLRCLIB.open()
        let upgraded = await YTMusic.fetchSources(
            for: plainTrack,
            needed: Set(LyricsSource.allCases),
            hub: { _, _ in
                await kugouStarted.enter()
                return hubWithKuGou
            },
            direct: { source, _ in
                if source == .kugou {
                    await kugouStarted.open()
                    return directKuGou
                }
                if source == .lrclib { await askedLRCLIB.enter() }
                return nil
            },
            youtube: { nil }
        )
        #expect(upgraded[.kugou] == directKuGou && upgraded[.kugou]?.isWordSynced == true)
        #expect(await askedLRCLIB.runs == 0, "exact-name LRCLIB miss from hub is not refetched")

        // Falls back to the hub's line-synced KuGou when direct KuGou returns nil
        let fallback = await YTMusic.fetchSources(
            for: plainTrack,
            needed: Set(LyricsSource.allCases),
            hub: { _, _ in hubWithKuGou },
            direct: { _, _ in nil },
            youtube: { nil }
        )
        #expect(fallback[.kugou] == hubKuGou)

        // Automatic and the picker both try the shorter names after a miss
        let plain = Lyrics(lines: ["Alpha"])
        for track in [featuredTrack, multiArtistTrack, topicTrack] {
            #expect(YTMusic.missingDirectSources(requested: [.lrclib], found: [:], hub: hubWithKuGou, for: track) == [.lrclib])
            #expect(YTMusic.waveTwoPlan(for: track, own: plain, agreed: [], answered: hubWithKuGou.answered).lrclib)
            #expect(!YTMusic.waveTwoPlan(for: track, own: plain, agreed: [hubKuGou], answered: hubWithKuGou.answered).lrclib)
        }
        let retried = await YTMusic.fetchSources(
            for: featuredTrack,
            needed: [.betterLyrics, .lrclib],
            hub: { _, _ in LyricsHub.Found(answered: ["golyrics", "lrclib"]) },
            direct: { source, _ in source == .lrclib ? directLRCLIB : nil },
            youtube: { nil }
        )
        #expect(retried[.lrclib] == directLRCLIB)
    }

    @Test func youtubeLyricsCachesWebFallbackOnlyAfterCleanAndroidUnresolved() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-yt-lyrics-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let api = YTMusic(auth: GoogleAuth(persists: false), store: FileStore(directory: dir), pages: PageStore(directory: dir.appending(path: "pages")))
        let plain = Lyrics(lines: ["Line one"], source: "Source: LyricFind")

        // Transient ANDROID_MUSIC failure falls back to WEB_REMIX without poisoning timedLyrics cache
        let afterError = try await api.fetchYouTubeLyrics(
            browseId: "MPLYt_err",
            android: { _ in throw YTMError(status: 503) },
            web: { _ in plain }
        )
        #expect(afterError == plain)
        #expect(api.apiCache.timedLyrics(for: "MPLYt_err") == nil)

        // Clean .unresolved caches the WEB_REMIX plain fallback
        let afterUnresolved = try await api.fetchYouTubeLyrics(
            browseId: "MPLYt_unres",
            android: { _ in .unresolved },
            web: { _ in plain }
        )
        #expect(afterUnresolved == plain)
        #expect(api.apiCache.timedLyrics(for: "MPLYt_unres") == .some(plain))

        // Cancellation stops immediately without calling web or caching
        await #expect(throws: CancellationError.self) {
            _ = try await api.fetchYouTubeLyrics(
                browseId: "MPLYt_cancel",
                android: { _ in throw CancellationError() },
                web: { _ in
                    Issue.record("web fallback should not run on cancellation")
                    return plain
                }
            )
        }
        #expect(api.apiCache.timedLyrics(for: "MPLYt_cancel") == nil)
    }

    @Test(.timeLimit(.minutes(1))) func inFlightCoalescingSharesAndroidLyricsAndRatingNextLookups() async throws {
        /// Waits until a spawned task starts, then long enough for it to join inside APICache's private `Joined` actor
        func waitForJoin(_ started: AsyncStream<Void>) async throws {
            var iterator = started.makeAsyncIterator()
            _ = await iterator.next()
            try await Task.sleep(for: .milliseconds(45))
        }

        let api = YTMusic(auth: GoogleAuth(persists: false))
        let cache = api.apiCache
        let timed = Lyrics(lines: ["Hello"], starts: [1], ends: [2], source: "Source: Musixmatch")

        // Concurrent androidLyrics calls coalesce and survive one waiter cancelling
        let androidGate = CallGate()
        let firstAndroid = Task {
            try await cache.coalesceAndroidLyrics(for: "MPLYt_coal") {
                await androidGate.enter()
                try Task.checkCancellation()
                return .resolved(timed)
            }
        }
        await androidGate.waitUntilEntered()
        let (androidJoined, markAndroidJoined) = AsyncStream.makeStream(of: Void.self)
        let secondAndroid = Task {
            markAndroidJoined.yield()
            return try await cache.coalesceAndroidLyrics(for: "MPLYt_coal") {
                await androidGate.enter()
                return .resolved(timed)
            }
        }
        try await waitForJoin(androidJoined)
        firstAndroid.cancel()
        await #expect(throws: CancellationError.self) { try await firstAndroid.value }
        await androidGate.open()
        #expect(try await secondAndroid.value == .resolved(timed))
        #expect(await androidGate.runs == 1)
        #expect(cache.timedLyrics(for: "MPLYt_coal") == .some(timed))

        // lyricsBrowseId joins an in-flight rating /next without starting a second /next
        let ratingGate = CallGate()
        let lyricsGate = CallGate()
        let ratingTask = Task {
            try await cache.coalesceRating(for: "vidJoin") {
                await ratingGate.enter()
                cache.storeTabIds(lyrics: "MPLYt_join", related: nil, for: "vidJoin")
                return (.like, .some("MPLYt_join"))
            }
        }
        await ratingGate.waitUntilEntered()
        let (ratingJoined, markRatingJoined) = AsyncStream.makeStream(of: Void.self)
        let joinedLyrics = Task {
            markRatingJoined.yield()
            return try await cache.coalesceLyricsBrowseId(for: "vidJoin") {
                await lyricsGate.enter()
                return "MPLYt_fallback"
            }
        }
        try await waitForJoin(ratingJoined)
        await ratingGate.open()
        #expect(try await ratingTask.value == .like)
        #expect(try await joinedLyrics.value == "MPLYt_join")
        let ratingRuns = await ratingGate.runs
        let lyricsRuns = await lyricsGate.runs
        #expect(ratingRuns == 1 && lyricsRuns == 0)

        // A rating the last account started is never joined after an account change
        let oldAccountGate = CallGate()
        let oldAccountRating = Task {
            try await cache.coalesceRating(for: "vidSwap") {
                await oldAccountGate.enter()
                return (.like, nil)
            }
        }
        await oldAccountGate.waitUntilEntered()
        api.clearAccountState()
        let swapped = try await api.apiCache.coalesceRating(for: "vidSwap") { (.dislike, nil) }
        #expect(swapped == .dislike)
        await oldAccountGate.open()
        #expect(try await oldAccountRating.value == .like)

        // When rating fails, lyricsBrowseId falls back cleanly to its own /next
        let failGate = CallGate()
        let fallbackGate = CallGate()
        await fallbackGate.open()
        let failingRating = Task {
            try await cache.coalesceRating(for: "vidFail") {
                await failGate.enter()
                throw YTMError(.notSignedIn, "signed out")
            }
        }
        await failGate.waitUntilEntered()
        let (failJoined, markFailJoined) = AsyncStream.makeStream(of: Void.self)
        let fallbackLyrics = Task {
            markFailJoined.yield()
            return try await cache.coalesceLyricsBrowseId(for: "vidFail") {
                await fallbackGate.enter()
                return "MPLYt_own"
            }
        }
        try await waitForJoin(failJoined)
        await failGate.open()
        await #expect(throws: YTMError.self) { try await failingRating.value }
        #expect(try await fallbackLyrics.value == "MPLYt_own")
        #expect(await fallbackGate.runs == 1)

        // When the rating caller cancels, the joined lyrics caller still gets the browseId
        let cancelRatingGate = CallGate()
        let unusedFallback = CallGate()
        let cancellingRating = Task {
            try await cache.coalesceRating(for: "vidCancel") {
                await cancelRatingGate.enter()
                try Task.checkCancellation()
                return (.dislike, .some("MPLYt_kept"))
            }
        }
        await cancelRatingGate.waitUntilEntered()
        let (cancelJoined, markCancelJoined) = AsyncStream.makeStream(of: Void.self)
        let survivingLyrics = Task {
            markCancelJoined.yield()
            return try await cache.coalesceLyricsBrowseId(for: "vidCancel") {
                await unusedFallback.enter()
                return "MPLYt_fallback"
            }
        }
        try await waitForJoin(cancelJoined)
        cancellingRating.cancel()
        await #expect(throws: CancellationError.self) { try await cancellingRating.value }
        await cancelRatingGate.open()
        #expect(try await survivingLyrics.value == "MPLYt_kept")
        #expect(await unusedFallback.runs == 0)

        // Concurrent lyricsBrowseId calls coalesce and survive one waiter cancelling
        let browseGate = CallGate()
        let firstBrowse = Task {
            try await cache.coalesceLyricsBrowseId(for: "vidTwo") {
                await browseGate.enter()
                try Task.checkCancellation()
                return "MPLYt_two"
            }
        }
        await browseGate.waitUntilEntered()
        let (browseJoined, markBrowseJoined) = AsyncStream.makeStream(of: Void.self)
        let secondBrowse = Task {
            markBrowseJoined.yield()
            return try await cache.coalesceLyricsBrowseId(for: "vidTwo") {
                await browseGate.enter()
                return "MPLYt_two"
            }
        }
        try await waitForJoin(browseJoined)
        firstBrowse.cancel()
        await #expect(throws: CancellationError.self) { try await firstBrowse.value }
        await browseGate.open()
        #expect(try await secondBrowse.value == "MPLYt_two")
        #expect(await browseGate.runs == 1)

        // lyricsBrowseId joins an in-flight signed-out radio /next without starting a second /next
        let radioGate = CallGate()
        let radioLyricsGate = CallGate()
        let radioTask = Task {
            try await cache.coalesceVideoRadio(for: "vidRadio", locale: .english) {
                await radioGate.enter()
                cache.storeTabIds(lyrics: "MPLYt_radio", related: "MPTRt_radio", for: "vidRadio")
                return [Track(id: "vidRadio", title: "Song", duration: 180)]
            }
        }
        await radioGate.waitUntilEntered()
        let (radioJoined, markRadioJoined) = AsyncStream.makeStream(of: Void.self)
        let lyricsFromRadio = Task {
            markRadioJoined.yield()
            return try await cache.coalesceLyricsBrowseId(for: "vidRadio") {
                await radioLyricsGate.enter()
                return "MPLYt_fallback"
            }
        }
        try await waitForJoin(radioJoined)
        await radioGate.open()
        #expect(try await radioTask.value.map(\.id) == ["vidRadio"])
        #expect(try await lyricsFromRadio.value == "MPLYt_radio")
        let radioRuns = await radioGate.runs
        let radioLyricsRuns = await radioLyricsGate.runs
        #expect(radioRuns == 1 && radioLyricsRuns == 0)

        // aiTags and captions cache resolved values in APICache
        // A second read that would answer false proves the first answer was kept
        let firstTag = try await cache.aiTags.value(for: "ai1") { true }
        let secondTag = try await cache.aiTags.value(for: "ai1") { false }
        #expect(firstTag && secondTag)
        let cap = Lyrics(lines: ["Caption line"], starts: [0], ends: [2])
        cache.captions.store(cap, for: "cap1")
        #expect(cache.captions.cached("cap1") == .some(cap))
    }

    @Test func kugouUsesPageSizeFiveAndMarkersOmitsChaptersWhenRequested() {
        let track = Track(id: "abc", title: "Song", artists: [ArtistRef(id: nil, name: "Artist")], duration: 180)
        #expect(KuGou.pageSize == 5)
        #expect(KuGou.searchQuery(for: track, artist: "Artist").first(where: { $0.0 == "pagesize" })?.1 == "5")

        let heatmapOnly = Markers.fieldMask(includeChapters: false)
        #expect(heatmapOnly.contains("markersList(markerType,markers(startMillis,durationMillis,intensityScoreNormalized))"))
        #expect(!heatmapOnly.contains("markersMap") && !heatmapOnly.contains("chapters"))
        let withChapters = Markers.fieldMask(includeChapters: true)
        #expect(withChapters.contains("markersList(markerType,markers(startMillis,durationMillis,intensityScoreNormalized))"))
        #expect(withChapters.contains("markersMap"))
    }

    @Test func moodsCachePersistsPerLocaleWithSevenDayTTL() throws {
        #expect(MoodsCache.shared.directory.lastPathComponent == "moods")
        let dir = URL.temporaryDirectory.appending(path: "ytm-moods-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = MoodsCache(directory: dir)
        let en = ContentLocale(language: "en", region: "US")
        let ja = ContentLocale(language: "ja", region: nil)
        let chips = MoodsAndGenres(
            moods: [Card(kind: .genre, id: "m1", title: "Chill", color: 0xA4C5FF)],
            genres: [Card(kind: .genre, id: "g1", title: "Jazz", color: 0x112233)]
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        cache.save(chips, for: en, fetchedAt: now)
        #expect(cache.load(for: en, now: now.addingTimeInterval(3 * 86_400)) == chips)
        #expect(cache.load(for: ja, now: now) == nil)
        #expect(cache.load(for: en, now: now.addingTimeInterval(MoodsCache.maxAge)) == nil, "expired after 7 days")

        // Saving past the limit trims the oldest locale file
        let locales = [
            en,
            ContentLocale(language: "fr", region: "FR"),
            ContentLocale(language: "de", region: "DE"),
            ContentLocale(language: "es", region: "ES"),
            ContentLocale(language: "it", region: "IT"),
        ]
        for (index, locale) in locales.prefix(MoodsCache.limit).enumerated() {
            cache.save(chips, for: locale, fetchedAt: now)
            cache.url(for: locale).touch(at: Date.now.addingTimeInterval(Double(-100 + index * 10)))
        }
        cache.save(chips, for: locales[MoodsCache.limit], fetchedAt: now)
        let kept = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        #expect(kept.count == MoodsCache.limit)
        #expect(cache.load(for: en, now: now) == nil, "oldest locale file was trimmed")
        #expect(cache.load(for: locales[MoodsCache.limit], now: now) == chips)
    }

    @Test func parsesMinimalRadarAlbumAndPlaylistVideoIds() throws {
        let albumResponse = try json(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{"secondaryContents":{"sectionListRenderer":{"contents":[
          {"musicShelfRenderer":{"contents":[
            {"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"vid1"}}},
            {"musicResponsiveListItemRenderer":{"overlay":{"musicItemThumbnailOverlayRenderer":{"content":{"musicPlayButtonRenderer":{"playNavigationEndpoint":{"watchEndpoint":{"videoId":"vid2"}}}}}}}}
          ]}}
        ]}}}}}
        """#)
        var albumSeen = Set<String>()
        #expect(Renderers.playlistVideoIds(Renderers.trackShelf(in: albumResponse)["contents"].array, seen: &albumSeen).ids == ["vid1", "vid2"])

        let items = try json(#"""
        [
          {"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"a","playlistSetVideoId":"S1"}}},
          {"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"a","playlistSetVideoId":"S1"}}},
          {"musicMultiRowListItemRenderer":{"onTap":{"watchEndpoint":{"videoId":"ep1"}}}},
          {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"NEXT"}}}}
        ]
        """#).array
        var seen = Set<String>()
        let parsed = Renderers.playlistVideoIds(items, seen: &seen)
        #expect(parsed.ids == ["a", "ep1"] && parsed.fetched == 3 && seen == ["S1", "ep1"])
    }

    @Test func aPlaylistStampFollowsItsSongsAndCountAlone() throws {
        func stamp(_ ids: [String], count: String, title: String = "List") throws -> PlaylistStamp? {
            let rows = ids.map { #"{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"\#($0)","playlistSetVideoId":"S\#($0)"}}}"# }
            return Renderers.playlistStamp(try json(#"""
            {"contents":{"twoColumnBrowseResultsRenderer":{
              "tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[{"musicResponsiveHeaderRenderer":{
                "title":{"runs":[{"text":"\#(title)"}]},"secondSubtitle":{"runs":[{"text":"\#(count)"}]}}}]}}}}],
              "secondaryContents":{"sectionListRenderer":{"contents":[{"musicPlaylistShelfRenderer":{"contents":[\#(rows.joined(separator: ","))]}}]}}}}}
            """#))
        }
        let first = try stamp(["a", "b"], count: "120 songs")
        #expect(first == PlaylistStamp(ids: ["a", "b"], count: 120))
        #expect(try stamp(["a", "b"], count: "120 songs", title: "Renamed") == first)
        #expect(try stamp(["b", "a"], count: "120 songs") != first, "moved")
        #expect(try stamp(["a", "b"], count: "121 songs") != first, "added past the first batch")
        #expect(try stamp([], count: "120 songs") == nil, "an answer without songs tells nothing")
    }
}
