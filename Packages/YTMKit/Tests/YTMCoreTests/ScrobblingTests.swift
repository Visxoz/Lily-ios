import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct LastFMAPITests {
    @Test func signsParametersInNameOrder() {
        var params: LastFMAPI.Params = [("token", "tok\u{e9}"), ("method", "auth.getSession"), ("api_key", "key")]
        LastFMAPI.sign(&params, secret: "secret")
        // md5 of "api_keykeymethodauth.getSessiontokentoké" + "secret".
        #expect(params.map(\.name) == ["api_key", "method", "token", "api_sig"])
        #expect(params.last?.value == "d918bc2b2785863c1487e7a79435acb2")
    }

    @Test func signsABatchByteOrdered() {
        var params: LastFMAPI.Params = [
            ("track[0]", "Jóga&Co =1"), ("timestamp[0]", "1700000000"), ("sk", "SK"),
            ("method", "track.scrobble"), ("artist[0]", "Björk"), ("api_key", "K"),
        ]
        LastFMAPI.sign(&params, secret: "S3cr3t")
        // Computed with `md5 -s` over the names and values in byte order, then the secret.
        #expect(params.last?.value == "d1fb4cc015330dc6598dfb4d2690839c")
    }

    @Test func encodesFormsAsBrowsersDo() {
        let body = HTTP.formEncoded([("a b", "Jóga&Co =1*~"), ("x", "")])
        #expect(String(decoding: body, as: UTF8.self) == "a+b=J%C3%B3ga%26Co+%3D1%2A%7E&x=")
    }

    @Test func readsErrorCodesAsYTMNativeDoes() {
        #expect(LastFMAPI.failure(code: 4, message: "", method: "auth.getSession") == .rejected("Last.fm error 4: "))
        #expect(LastFMAPI.failure(code: 4, message: "", method: "track.scrobble") == .failed("Last.fm error 4: "))
        #expect(LastFMAPI.failure(code: 15, message: "", method: "track.scrobble") == .failed("Last.fm error 15: "))
        #expect(LastFMAPI.failure(code: 6, message: "x", method: "track.scrobble") == .rejected("Last.fm error 6: x"))
        #expect(LastFMAPI.failure(code: 9, message: "", method: "track.scrobble") == .signedOut)
        #expect(LastFMAPI.failure(code: 14, message: "", method: "auth.getSession") == .notYetAllowed)
        #expect(LastFMAPI.failure(code: 10, message: "", method: "auth.getToken") == .invalidKeys)
        #expect(LastFMAPI.failure(code: 11, message: "", method: "track.scrobble") == .failed("Last.fm error 11: "))
        #expect(LastFMAPI.failure(code: 29, message: "", method: "user.getRecentTracks") == .rateLimited(.seconds(30)))
    }

    @Test func readsWhyPlaysWereIgnored() throws {
        let one = try JSON(data: Data(##"{"scrobbles":{"scrobble":{"ignoredMessage":{"code":"5","#text":"Daily scrobble limit exceeded"}},"@attr":{"accepted":0,"ignored":1}}}"##.utf8))
        #expect(LastFMAPI.ignored(one) == ["code 5: Daily scrobble limit exceeded"])
        let many = try JSON(data: Data(##"{"scrobbles":{"scrobble":[{"ignoredMessage":{"code":"0","#text":""}},{"ignoredMessage":{"code":"3","#text":"Timestamp too old"}}]}}"##.utf8))
        #expect(LastFMAPI.ignored(many) == ["code 3: Timestamp too old"])
        #expect(LastFMAPI.ignored(try JSON(data: Data("{}".utf8))).isEmpty, "an odd reply")
    }

    @Test func playsTakeTheFirstArtistAndNeedATitle() {
        let start = Date(timeIntervalSince1970: 1_700_000_000.7)
        let track = Track(
            id: "v", title: "Song", artists: [ArtistRef(id: nil, name: "A"), ArtistRef(id: nil, name: "B")],
            album: AlbumRef(id: "MPRE", name: "Album"), duration: 200
        )
        typealias Play = ScrobbleService.Play
        #expect(Play(track, at: start) == Play(artist: "A", track: "Song", album: "Album", duration: 200, timestamp: 1_700_000_000))
        #expect(Play(Track(id: "v", title: "Song"), at: start) == nil, "no artist")
        #expect(Play(Track(id: "v", title: "", artists: [ArtistRef(id: nil, name: "A")]), at: start) == nil)
    }
}

@Suite struct ListenBrainzTests {
    @Test func describesAListenAsListenBrainzReadsIt() throws {
        let play = ScrobbleService.Play(artist: "Artist", track: "Track", duration: 185, timestamp: 1_700_000_000)
        let single = ListenBrainzAPI.Submission(listenType: "single", payload: [.init(play, listenedAt: play.timestamp)])
        let json = try JSON(data: ListenBrainzAPI.body(single))
        #expect(json["listen_type"].string == "single")
        let listen = json["payload"][0]
        #expect(listen["listened_at"].int == 1_700_000_000)
        let metadata = listen["track_metadata"]
        #expect(metadata["artist_name"].string == "Artist")
        #expect(metadata["track_name"].string == "Track")
        #expect(!metadata["release_name"].exists, "no album, no key")
        #expect(metadata["additional_info", "duration_ms"].int == 185_000)
        #expect(metadata["additional_info", "music_service"].string == "music.youtube.com")

        for length in [0, Int.max] {
            var odd = play
            odd.duration = length
            let now = try JSON(data: ListenBrainzAPI.body(.init(listenType: "playing_now", payload: [.init(odd, listenedAt: nil)])))
            #expect(!now["payload"][0]["listened_at"].exists, "playing now has no time")
            #expect(!now["payload"][0]["track_metadata", "additional_info", "duration_ms"].exists, "no length of \(length)")
        }
    }

    @Test func readsStatusesAsLilyForWindowsDoes() {
        #expect(ListenBrainzAPI.failure(status: 401, error: "") == .signedOut)
        #expect(ListenBrainzAPI.failure(status: 400, error: "x") == .rejected("ListenBrainz answered 400: x"))
        #expect(ListenBrainzAPI.failure(status: 429, error: "") == .failed("ListenBrainz answered 429: "))
    }

    @Test func takesOnlyATokenShapedLikeAUUID() {
        #expect(ListenBrainzAPI.isToken("3f2c9a1e-7b4d-4e8a-9c0f-1a2b3c4d5e6f"))
        #expect(!ListenBrainzAPI.isToken("a\r\nX-Other: b"), "no header injection")
        #expect(!ListenBrainzAPI.isToken(""))
        #expect(!ListenBrainzAPI.isToken("tökén"))
    }
}

@Suite struct PendingScrobblesTests {
    private func play(_ n: Int) -> ScrobbleService.Play {
        ScrobbleService.Play(artist: "A", track: String(n), timestamp: Int64(n))
    }

    @Test func keepsPendingPlaysInOrderWithinTheLimit() {
        let limit = ScrobbleService.Pending.limit, batchSize = ScrobbleService.Pending.batchSize
        var pending = ScrobbleService.Pending()
        for n in 0..<limit + 2 { pending.push(play(n)) }
        #expect(pending.plays.count == limit)
        let batch = pending.beginBatch(one: false)
        #expect(batch.count == batchSize)
        #expect(batch.first?.timestamp == 2, "the oldest were dropped")

        // A new play pushes out the oldest while the batch is on its way.
        pending.push(play(limit + 2))
        pending.finishBatch()
        let single = pending.beginBatch(one: true)
        #expect(single.count == 1)
        #expect(single.first?.timestamp == Int64(2 + batchSize), "only the sent plays are gone")
        // The pushed-out play was one of the batch, so one fewer goes.
        #expect(pending.plays.count == limit - batchSize + 1)

        pending.hold(for: "a")
        #expect(!pending.isEmpty, "untagged plays from before go to the account")
        pending.hold(for: "a")
        #expect(!pending.isEmpty, "the same account keeps its plays")
        pending.hold(for: "b")
        #expect(pending.isEmpty, "another account gets none of them")
    }

    @Test func matchingEntriesPastTheBatchStayQueuedEvenWhenTheLimitDropsAnOlderOne() {
        var pending = ScrobbleService.Pending()
        let repeated = play(1)
        let limit = ScrobbleService.Pending.limit
        for _ in 0..<limit { pending.push(repeated) }
        let sent = pending.beginBatch(one: false)
        pending.push(repeated)
        pending.finishBatch()
        #expect(pending.plays.count == limit - sent.count + 1)
        _ = pending.beginBatch(one: true)
        pending.finishBatch()
        #expect(pending.plays.count == limit - sent.count)
    }

    @Test func survivesASaveAndLoad() throws {
        var pending = ScrobbleService.Pending()
        pending.push(play(1))
        pending.hold(for: "a")
        _ = pending.beginBatch(one: false)
        var loaded = try JSONDecoder().decode(ScrobbleService.Pending.self, from: JSONEncoder().encode(pending))
        loaded.finishBatch()
        #expect(loaded.plays == pending.plays && loaded.account == "a")
    }

    @Test func nowPlayingOptOutOfConstrainedNetworksWhileScrobbleStaysAllowed() throws {
        let url = try #require(URL(string: "https://ws.audioscrobbler.com/2.0/"))
        let scrobble = try ScrobbleService.prepared(URLRequest(url: url))
        let nowPlaying = try ScrobbleService.prepared(URLRequest(url: url), allowsConstrained: false)
        #expect(scrobble.allowsConstrainedNetworkAccess)
        #expect(!nowPlaying.allowsConstrainedNetworkAccess)
    }

    @Test func parsesRetryAfterAndListenBrainzRateLimitHeaders() throws {
        let url = try #require(URL(string: "https://api.listenbrainz.org/1/submit-listens"))
        let retryAfter = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "12"]))
        #expect(ScrobbleService.rateLimitDelay(in: retryAfter) == .seconds(12))

        let resetIn = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["X-RateLimit-Reset-In": "7.5"]))
        #expect(ScrobbleService.rateLimitDelay(in: resetIn) == .milliseconds(7_500))

        let clampedLow = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["X-RateLimit-Reset-In": "0"]))
        #expect(ScrobbleService.rateLimitDelay(in: clampedLow) == .seconds(1))

        let clampedHigh = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "9999"]))
        #expect(ScrobbleService.rateLimitDelay(in: clampedHigh) == .seconds(1800))

        let none = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: nil))
        #expect(ScrobbleService.rateLimitDelay(in: none) == nil)
    }

    private static func recentTracksPage(_ page: Int, total: Int) throws -> JSON {
        let ts = 1_700_000_000 - page * 100
        let json = #"""
        {"recenttracks":{"@attr":{"totalPages":"\#(total)"},"track":[
          {"name":"Track \#(page)","artist":{"#text":"Artist \#(page)"},"album":{"#text":"Album"},"date":{"uts":"\#(ts)"}}
        ]}}
        """#
        return try JSON(data: Data(json.utf8))
    }

    @Test func parallelLastFMHistoryPreservesOrderAndBoundsConcurrency() async throws {
        let total = 7
        let state = Mutex<(inFlight: Int, maxInFlight: Int, pages: [Int])>((0, 0, []))
        let progressSeen = Mutex<[(Int, Int)]>([])
        let history = try await LastFMAPI.scrobbles(
            progress: { done, all in
                progressSeen.withLock { $0.append((done, all)) }
            },
            pageInterval: .zero
        ) { page in
            state.withLock { s in
                s.inFlight += 1
                s.maxInFlight = max(s.maxInFlight, s.inFlight)
                s.pages.append(page)
            }
            // Earlier pages sleep slightly longer so completions arrive out of order
            try await Task.sleep(for: .milliseconds((total - page + 1) * 5))
            state.withLock { $0.inFlight -= 1 }
            return try Self.recentTracksPage(page, total: total)
        }
        let metrics = state.withLock { $0 }
        #expect(metrics.maxInFlight <= LastFMAPI.maxPageConcurrency)
        #expect(metrics.maxInFlight >= 2, "pages after page 1 should overlap")
        #expect(Set(metrics.pages) == Set(1...total))
        #expect(history.plays.map { history.songs[$0.song].title } == (1...total).map { "Track \($0)" })
        let updates = progressSeen.withLock { $0 }
        #expect(updates.first?.0 == 1 && updates.first?.1 == total)
        #expect(updates.last?.0 == total && updates.last?.1 == total)
    }

    @Test func parallelLastFMHistoryBoundsLookaheadWhenEarlyPageStalls() async throws {
        let total = 20
        let (releasePage2, finishPage2) = AsyncStream<Void>.makeStream()
        let (page2Entered, markPage2Entered) = AsyncStream<Void>.makeStream()
        let launched = Mutex<[Int]>([])
        let historyTask = Task {
            try await LastFMAPI.scrobbles(progress: { _, _ in }, pageInterval: .zero) { page in
                launched.withLock { $0.append(page) }
                if page == 2 {
                    markPage2Entered.yield(())
                    for await _ in releasePage2 {}
                }
                return try Self.recentTracksPage(page, total: total)
            }
        }
        var entered = page2Entered.makeAsyncIterator()
        _ = await entered.next()
        // Wait for fast pages ahead of stalled page 2 to finish and hit the lookahead cap
        try await Task.sleep(for: .milliseconds(60))
        let maxWhileStalled = launched.withLock { $0.max() ?? 0 }
        #expect(maxWhileStalled - 2 < LastFMAPI.maxPendingLookahead, "stalled page 2 must cap lookahead in pending")

        finishPage2.finish()
        let history = try await historyTask.value
        #expect(history.plays.map { history.songs[$0.song].title } == (1...total).map { "Track \($0)" })
    }

    @Test func parallelLastFMHistoryShares429BackoffAcrossWorkers() async throws {
        let total = 6
        let state = Mutex<(hit429At: ContinuousClock.Instant?, page2Hits: Int, after429: [(Int, ContinuousClock.Instant)])>(
            (nil, 0, [])
        )
        let history = try await LastFMAPI.scrobbles(progress: { _, _ in }, pageInterval: .milliseconds(5)) { page in
            let now = ContinuousClock.now
            let shouldRateLimit = state.withLock { s -> Bool in
                if s.hit429At != nil { s.after429.append((page, now)) }
                if page == 2, s.page2Hits == 0 {
                    s.page2Hits = 1
                    s.hit429At = now
                    return true
                }
                return false
            }
            if shouldRateLimit {
                throw ScrobbleService.Failure.rateLimited(.milliseconds(120))
            }
            // Brief sleep so page 2's 429 lands before the remaining pages are launched
            if page >= 3 && page <= 4 { try await Task.sleep(for: .milliseconds(25)) }
            return try Self.recentTracksPage(page, total: total)
        }
        #expect(history.plays.map { history.songs[$0.song].title } == (1...total).map { "Track \($0)" })
        let snapshot = state.withLock { $0 }
        let hitAt = try #require(snapshot.hit429At)
        // Both page 2's retry and newly launched pages 5 and 6 must honour the shared 429 pause
        let gated = snapshot.after429.filter { $0.0 == 2 || $0.0 >= 5 }
        #expect(gated.count >= 3)
        for (page, startedAt) in gated {
            #expect(startedAt - hitAt >= .milliseconds(90), "page \(page) must wait for shared 429 backoff")
        }
    }
}
