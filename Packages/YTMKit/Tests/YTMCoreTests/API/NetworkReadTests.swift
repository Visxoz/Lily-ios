import Foundation
import Testing
@testable import YTMCore

/// Count what actually reaches URLSession, including any extra visitor and retry calls
@Suite(.serialized, .timeLimit(.minutes(1))) struct NetworkReadTests: StubbedSuite {
    static let stub = StubLog()
    var requests: [URLRequest] { Self.stub.seenRequests.withLock { $0 } }

    func withAPI(
        _ replies: [StubLog.Reply], auth: GoogleAuth = GoogleAuth(persists: false), _ run: (YTMusic) async throws -> Void
    ) async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = StubServer<Self>.session
        defer { session.invalidateAndCancel() }
        Self.stub.reset(replies)
        let api = YTMusic(
            auth: auth, store: FileStore(directory: directory),
            pages: PageStore(directory: directory.appending(path: "pages")), session: session
        )
        _ = api.setContentLocale(language: "en", region: "GB")
        try await run(api)
    }

    func reply(_ json: String, status: Int = 200, mask: String? = nil) -> StubLog.Reply {
        StubLog.Reply(status: status, headers: [:], body: Data(json.utf8), mask: mask)
    }

    @Test func addingPastARefusedBatchCountsTheBatchesBeforeIt() async throws {
        let auth = try await signedInAuth()
        let ids = (0..<150).map { String(format: "song%07d", $0) }
        let (added, refused) = (reply(#"{"status":"STATUS_SUCCEEDED"}"#), reply(#"{"status":"STATUS_FAILED"}"#))
        func holding(_ held: [String]) -> StubLog.Reply {
            let rows = held.map { #"{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"\#($0)"}}}"# }.joined(separator: ",")
            return reply(#"""
            {"contents":{"twoColumnBrowseResultsRenderer":{"secondaryContents":{"sectionListRenderer":{"contents":[
              {"musicPlaylistShelfRenderer":{"contents":[\#(rows)]}}
            ]}}}}}
            """#)
        }

        try await withAPI([added, refused, holding(Array(ids.prefix(100)) + [ids[120]]), added], auth: auth) { api in
            let count = try await api.addMissing(to: "PL1", videoIds: ids)
            #expect(count == 149)
            #expect(requests.map { $0.url?.lastPathComponent } == ["edit_playlist", "edit_playlist", "browse", "edit_playlist"])
        }
        try await withAPI([added, refused, holding(ids)], auth: auth) { api in
            let count = try await api.addMissing(to: "PL1", videoIds: ids)
            #expect(count == 100, "the second batch was all there already")
            #expect(requests.count == 3)
        }
    }

    @Test func aFreshPublicHomeSkipsBothRequestsAndReloadStillRefreshes() async throws {
        // Both calls get the same shelves so it doesn't matter which gets there first.
        let shelves = reply(browsePage(#"""
          {"musicShelfRenderer":{"contents":[\#(row(1))]}},
          {"musicCarouselShelfRenderer":{"contents":[{"musicTwoRowItemRenderer":{"title":{"simpleText":"Album"},
            "navigationEndpoint":\#(browse("MPRE1", "MUSIC_PAGE_TYPE_ALBUM"))}}]}},
          {"musicCarouselShelfRenderer":{"contents":[{"musicTwoRowItemRenderer":{"title":{"simpleText":"Artist"},
            "navigationEndpoint":\#(browse("UC1", "MUSIC_PAGE_TYPE_ARTIST"))}}]}},
          {"gridRenderer":{"items":[{"musicNavigationButtonRenderer":{"buttonText":{"simpleText":"Jazz"},
            "clickCommand":{"browseEndpoint":{"browseId":"FEmusic_moods_and_genres_category","params":"j"}}}}]}}
        """#))
        try await withAPI(Array(repeating: shelves, count: 4)) { api in
            #expect(await api.savedPublicHome(maxAge: 1_800) == nil)
            let live = try await api.page(.home)
            #expect(live.sections.count == 4)
            let saved = try #require(await api.savedPublicHome(maxAge: 1_800))
            #expect(saved.page == live)
            #expect(requests.count == 2)
            _ = try await api.page(.home, includePodcasts: true, reload: true)
            #expect(requests.count == 4)
            _ = api.setContentLocale(language: "en", region: "US")
            #expect(await api.savedPublicHome(maxAge: 1_800) == nil)
            _ = api.setContentLocale(language: "en", region: "GB")
            api.forgetSavedContentPages()
            #expect(await api.savedPublicHome(maxAge: 1_800) == nil)
        }
    }

    @Test func moodChipsUseOnlyTheCurrentClientsCache() async throws {
        #expect(PageStore.shared.moods?.directory == MoodsCache.shared.directory)
        for title in ["Chill", "Focus"] {
            let chips = reply(browsePage(#"""
              {"gridRenderer":{"items":[{"musicNavigationButtonRenderer":{"buttonText":{"simpleText":"\#(title)"},
                "clickCommand":{"browseEndpoint":{"browseId":"FEmusic_moods_and_genres_category","params":"c"}}}}]}}
            """#))
            try await withAPI([chips]) { api in
                #expect(api.pages.moods == nil)
                let first = try await api.moodsAndGenres()
                #expect(first.all.map(\.title) == [title])
                #expect(try await api.moodsAndGenres() == first)
                #expect(requests.count == 1)
            }
        }
    }

    @Test func playTakesSongsAndVideosFromTheAliasAndFollowsAnEmptyOne() async throws {
        let alias = Card(kind: .artist, id: "UCalias", title: "Radiohead")
        let empty = #"""
        {"header":{"musicImmersiveHeaderRenderer":{"title":{"simpleText":"Radiohead"},
          "shareEndpoint":{"shareEntityEndpoint":{"serializedShareEntity":"GhhVQ3JfaXlVQU5jbjlPWF95eTlwaVlvTHc%3D"}}}}}
        """#
        try await withAPI([reply(artistFixture), reply(empty), reply(artistFixture)]) { api in
            let first = try await api.tracks(of: alias)
            #expect(first.map(\.id) == ["creep", "XFk"])
            #expect(requests.count == 1)
            #expect(try await api.tracks(of: alias) == first)
            #expect(requests.count == 3)
            let mask = "responseContext.visitorData," + FieldMasks.artistSongs(authenticated: false)
            #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "X-Goog-FieldMask") == mask })
        }
    }

    /// The discography is asked for beside the artist, and again only where that try was no use
    @Test(arguments: [("UCr_iyUANcn9OX_yy9piYoLw", 200, 0), ("UCr_iyUANcn9OX_yy9piYoLw", 500, 1), ("UCalias", 200, 1)])
    func anArtistPageAsksForItsDiscographyAlongside(id: String, early: Int, again: Int) async throws {
        let grid = browsePage(#"""
          {"gridRenderer":{"items":[{"musicTwoRowItemRenderer":{"title":{"simpleText":"New"},"subtitle":{"runs":[{"text":"Album"}]},
            "navigationEndpoint":\#(browse("MPREb_new", "MUSIC_PAGE_TYPE_ALBUM"))}}]}}
        """#)
        let artist = reply(artistFixture), discography = FieldMasks.artistDiscography
        try await withAPI([reply(grid, status: early, mask: discography), reply(grid, mask: discography), artist, artist]) { api in
            let page = try await api.page(.artist(id))
            guard case .cards(let albums) = page.sections[1] else {
                Issue.record("expected albums")
                return
            }
            #expect(albums.cards.map(\.id) == ["MPREb_new", "MPREb_wrong"])
            let asked = requests.filter { $0.value(forHTTPHeaderField: "X-Goog-FieldMask")?.contains(discography) == true }
            let tries = asked.count(where: { !$0.allowsConstrainedNetworkAccess })
            // An alias can drop its try before it is sent
            #expect(tries == 1 || tries == 0 && id == "UCalias", "one early try, refused in Low Data Mode")
            #expect(asked.count(where: \.allowsConstrainedNetworkAccess) == again)
        }
    }

    @Test func aSmallArtistSendsNothingPastTheEarlyTry() async throws {
        let small = artistFixture.replacing("moreContentButton", with: "unused")
        let grid = browsePage(#"""
          {"gridRenderer":{"items":[],"continuations":[{"nextContinuationData":{"continuation":"more"}}]}}
        """#)
        let replies = [reply(grid, mask: FieldMasks.artistDiscography), reply(small)]
        try await withAPI(replies) { api in
            let page = try await api.page(.artist("UCr_iyUANcn9OX_yy9piYoLw"))
            #expect(page.sections.map(\.title) == ["Songs", "Albums", "Singles & EPs", "Fans might also like"])
            #expect(requests.count <= 2)
        }
    }

    @Test func artistThumbnailsFollowAliasesCacheMissesAndUseSavedPages() async throws {
        let visual = #"""
        {"header":{"musicVisualHeaderRenderer":{"title":{"runs":[{"text":"Channel"}]},
          "foregroundThumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[
            {"url":"https://yt3.ggpht.com/avatar=s800-c-k-no-rj","width":800}]}}},
          "thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[
            {"url":"https://lh3.googleusercontent.com/banner=w1440-h600","width":1440}]}}}}}}
        """#
        let emptyAlias = #"""
        {"header":{"musicImmersiveHeaderRenderer":{
          "shareEndpoint":{"shareEntityEndpoint":{"serializedShareEntity":"GhhVQ3JfaXlVQU5jbjlPWF95eTlwaVlvTHc%3D"}}}}}
        """#
        // Protobuf field 3 length 0 decodes to an empty string and must not trigger an extra browse
        let blankAlias = #"""
        {"header":{"musicImmersiveHeaderRenderer":{
          "shareEndpoint":{"shareEntityEndpoint":{"serializedShareEntity":"GgA"}}}}}
        """#
        let badHost = #"""
        {"header":{"musicImmersiveHeaderRenderer":{"thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[
          {"url":"https://evil.example/a.jpg","width":544}]}}}}}}
        """#
        try await withAPI([
            reply(visual),
            reply(emptyAlias),
            reply(artistFixture),
            reply(blankAlias),
            reply(badHost),
            reply("not json"),
            reply(visual),
        ]) { api in
            let saved = Page(header: PageHeader(label: "Artist", title: "Saved", thumbnail: "https://lh3.googleusercontent.com/saved=w1440-h600", banner: true), sections: [])
            api.pages.save(saved, for: .artist("UCsaved"))
            // Offline lookup reads saved pages without touching the network
            let offline = await api.artistThumbnails(for: ["UCsaved", "UCvisual", "", "../bad"], allowNetwork: false)
            #expect(offline.found == ["UCsaved": "https://lh3.googleusercontent.com/saved=w240-h240-p-l80-rj"])
            #expect(offline.confirmedMissing.isEmpty)
            #expect(requests.isEmpty)

            let first = await api.artistThumbnails(for: ["UCvisual", "UCvisual"])
            #expect(first.found == ["UCvisual": "https://yt3.ggpht.com/avatar=w240-h240-c-l80-rj"])
            #expect(first.confirmedMissing.isEmpty)

            // Alias follow caches under both the alias and the canonical channel ID
            let alias = await api.artistThumbnails(for: ["UCalias"])
            #expect(alias.found == ["UCalias": "https://lh3.googleusercontent.com/b=w240-h240-p-l80-rj"])
            let canonical = await api.artistThumbnails(for: ["UCr_iyUANcn9OX_yy9piYoLw"])
            #expect(canonical.found == ["UCr_iyUANcn9OX_yy9piYoLw": "https://lh3.googleusercontent.com/b=w240-h240-p-l80-rj"])
            #expect(requests.count == 3)

            // Confirmed nil misses (including empty alias and disallowed hosts) are cached without retries
            let blank = await api.artistThumbnails(for: ["UCblank"])
            #expect(blank.found.isEmpty && blank.confirmedMissing == ["UCblank"])
            let disallowed = await api.artistThumbnails(for: ["UCbadHost"])
            #expect(disallowed.found.isEmpty && disallowed.confirmedMissing == ["UCbadHost"])
            #expect(requests.count == 5)
            let cachedMiss = await api.artistThumbnails(for: ["UCblank", "UCbadHost"])
            #expect(cachedMiss.found.isEmpty && cachedMiss.confirmedMissing == ["UCblank", "UCbadHost"])
            #expect(requests.count == 5)

            // Transient HTTP failures stay unconfirmed and retry on the next call
            let failed = await api.artistThumbnails(for: ["UCflaky"])
            #expect(failed.found.isEmpty && failed.confirmedMissing.isEmpty)
            let retried = await api.artistThumbnails(for: ["UCflaky"])
            #expect(retried.found == ["UCflaky": "https://yt3.ggpht.com/avatar=w240-h240-c-l80-rj"])
            #expect(requests.count == 7)

            let expectedMask = FieldMasks.artistThumbnail
            #expect(requests.allSatisfy {
                let mask = $0.value(forHTTPHeaderField: "X-Goog-FieldMask") ?? ""
                return mask == expectedMask || mask == "responseContext.visitorData," + expectedMask
            })
        }
    }

    /// Artist "a" already known, or on its first read as "b" is
    @Test(arguments: [false, true]) func collaboratorsOnlyDateTheSameReleaseOncePerRefresh(oneKnown: Bool) async throws {
        // Every reply contains all three parts so either artist can finish first
        let record = reply(#"""
        {"responseContext":{"visitorData":"from_artist"},
         "microformat":{"microformatDataRenderer":{"publishDate":"2019-12-08"}},
         \#(artistFixture.dropFirst())
        """#)
        let heard = ["a", "b"].map { Track(id: $0, title: $0, artists: [ArtistRef(id: $0, name: $0)]) }
        let now = try Date("2019-12-15T12:00:00Z", strategy: .iso8601)
        var initial = ReleaseRadar()
        if oneKnown { initial.known["a"] = ["MPREb_old"] }
        try await withAPI(Array(repeating: record, count: 8)) { api in
            for pass in 1...2 {
                let answer = await api.refreshReleaseRadar(initial, library: nil, sorts: [:], heard: heard, at: now)
                #expect(!answer.offline && answer.radar.checked.count == 2)
                #expect(answer.radar.cards.map(\.id) == ["MPREb_ill"])
                #expect(requests.filter { $0.url?.lastPathComponent == "player" }.count == pass)
                #expect(requests.count == 4 * pass, "two artist browses, one shared album browse, one player uploadDate")
            }
        }
    }

    @Test func aColdRadioSuppliesTheVisitorDurationAndTabsButNeverCachesAMix() async throws {
        try await withAPI([reply(radioFixture), reply(radioFixture)]) { api in
            let id = "pRIZohFFOMo"
            var track = try #require(try await api.radio(videoId: id).first)
            track.duration = nil
            #expect(try await api.withLength(track).duration == 183)
            #expect(try await api.lyricsBrowseId(id) == "MPLYt_lyrics")
            #expect(api.apiCache.relatedBrowseId(for: id) == "MPTRt_related")
            #expect(try await api.innerTube.visitorData() == "from_next")
            #expect(requests.count == 1)
            #expect(try await api.radio(videoId: id).count == 3)
            #expect(requests.map { $0.url?.lastPathComponent } == ["next", "next"])
            let mask = FieldMasks.radio(authenticated: false)
            #expect(requests.compactMap { $0.value(forHTTPHeaderField: "X-Goog-FieldMask") } == ["responseContext.visitorData," + mask, mask])
        }
    }

    @Test func coldTabsPickUpAVisitorOnceWhileWarmRepliesLeaveItOut() async throws {
        try await withAPI([reply(radioFixture), reply(radioFixture)]) { api in
            for id in ["pRIZohFFOMo", "a8dzSKRtctU"] {
                let browseId = try await api.lyricsBrowseId(id)
                #expect(browseId == "MPLYt_lyrics")
            }
            #expect(try await api.innerTube.visitorData() == "from_next")
            let masks = requests.compactMap { $0.value(forHTTPHeaderField: "X-Goog-FieldMask") }
            #expect(masks == ["responseContext.visitorData," + FieldMasks.lyricsNext, FieldMasks.lyricsNext])
        }
    }

    @Test func aColdJamQueueAsksOnlyForTheQueue() async throws {
        let queue = reply(#"{"responseContext":{"visitorData":"from_queue"},"queueDatas":[]}"#)
        try await withAPI([queue]) { api in
            let songs = try await api.jamTracks(videoIds: ["pRIZohFFOMo"])
            #expect(songs.isEmpty)
            #expect(try await api.innerTube.visitorData() == "from_queue")
            #expect(requests.map { $0.url?.lastPathComponent } == ["get_queue"])
        }
    }

    @Test func overlappingCreditReadsShareARequestAndOnlyKeepDefiniteAnswers() async throws {
        let credit = reply(#"""
        {"onResponseReceivedActions":[{"openPopupAction":{"popup":{"dismissableDialogRenderer":{"sections":[
         {"dismissableDialogContentSectionRenderer":{"title":{"simpleText":"Written by"},"subtitle":{"simpleText":"A"}}}
        ]}}}}]}
        """#)
        try await withAPI([reply("{}", status: 400), credit, reply("{}", status: 404)]) { api in
            let id = "song1234567"
            await #expect(throws: YTMError.self) { try await api.credits(videoId: id) }
            async let first = api.credits(videoId: id)
            async let second = api.credits(videoId: id)
            let results = try await [first, second]
            #expect(results == Array(repeating: [Credit(role: "Written by", names: ["A"])], count: 2))
            #expect(try await api.credits(videoId: "none1234567").isEmpty)
            #expect(try await api.credits(videoId: "none1234567").isEmpty)
            #expect(requests.count == 3)
        }
    }

    @Test func looksUpTheAlbumARowLeftOut() async throws {
        func queued(_ byline: String, wrapped: Bool = false) -> String {
            let song = #"{"playlistPanelVideoRenderer":{"longBylineText":{"runs":[{"text":"Rick Astley"},{"text":" • "},\#(byline)]}}}"#
            let content = wrapped ? #"{"playlistPanelVideoWrapperRenderer":{"primaryRenderer":\#(song)}}"# : song
            return #"{"queueDatas":[{"content":\#(content)}]}"#
        }
        let link = #"""
        {"text":"Whenever You Need Somebody","navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_w",
          "browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ALBUM"}}}}}
        """#
        let replies = [queued(link), queued(link, wrapped: true), queued(#"{"text":"1.8B views"}"#)]
        try await withAPI(replies.map { reply($0) }) { api in
            let id = "lYBUbBu4W08"
            let plain = try await api.album(ofSong: id)
            let wrapped = try await api.album(ofSong: id)
            #expect(plain == AlbumRef(id: "MPREb_w", name: "Whenever You Need Somebody"))
            #expect(wrapped == plain, "wrapped with its video")
            await #expect(throws: YTMError.self, "a video names none") { try await api.album(ofSong: id) }
        }
    }

    @Test func onlyASongMayHaveAnUnnamedAlbum() {
        #expect(Track(id: "s", title: "S").mayHaveAlbum)
        #expect(!Track(id: "v", title: "V", isVideo: true).mayHaveAlbum)
        #expect(!Track(id: "u", title: "U", isUpload: true).mayHaveAlbum)
        #expect(!Track(id: "e", title: "E", episode: "").mayHaveAlbum)
        #expect(Track(id: "v", title: "V", album: AlbumRef(id: "MPREb_w", name: "W"), isVideo: true).mayHaveAlbum)
    }

    private func album(_ credits: [String], duration: String = "3:21", type: String = "OMV") -> String {
        let menu = credits.map {
            #"{"menuNavigationItemRenderer":{"navigationEndpoint":{"browseEndpoint":{"browseId":"\#($0)"}}}}"#
        }.joined(separator: ",")
        let watch = watchConfig("MUSIC_VIDEO_TYPE_" + type)
        return #"""
        {"microformat":{"microformatDataRenderer":{"urlCanonical":"https://music.youtube.com/playlist?list=OLAKalbum"}},
         "header":{"musicDetailHeaderRenderer":{"title":{"simpleText":"Album"}}},
         "contents":{"twoColumnBrowseResultsRenderer":{"secondaryContents":{"sectionListRenderer":{"contents":[
          {"musicShelfRenderer":{"contents":[{"musicResponsiveListItemRenderer":{
           "playlistItemData":{"videoId":"video123456"},
           "flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[
            {"text":"Song 1","navigationEndpoint":{"watchEndpoint":{"videoId":"video123456",\#(watch)}}}
           ]}}}],
           "fixedColumns":[{"musicResponsiveListItemFixedColumnRenderer":{"text":{"simpleText":"\#(duration)"}}}],
           "menu":{"menuRenderer":{"items":[\#(menu)]}}
          }}]}}
         ]}}}}}
        """#
    }

    @Test func anAlbumCanNameTheSongBehindItsVideoInOneRequest() async throws {
        let source = album(["UCother", "MPTCsong1234567", "MPTCsong1234567"])
        try await withAPI([reply(source)]) { api in
            let page = try await api.page(.album("MPREb123"))
            let track = try #require(page.headerTracks.first)
            #expect(track.id == "song1234567" && !track.isVideo)
            #expect(track.title == "Song 1" && track.trackNumber == 1 && track.duration == 201)
            #expect(requests.count == 1)
            #expect(requests.first?.value(forHTTPHeaderField: "X-Goog-FieldMask")?.contains("menuNavigationItemRenderer.navigationEndpoint.browseEndpoint.browseId") == true)
        }
    }

    @Test func uncertainAlbumLinksStillUseThePlaylistAndOtherPagesKeepTheirIds() async throws {
        let credit = "MPTCsong1234567"
        for source in [
            album([]), album(["MPTCshort"]), album(["MPTCvideo123456"]), album([credit, "MPTCdupe1234567"]),
            album([credit], duration: ""), album([credit], duration: "0:00"),
        ] {
            let details = try Renderers.album(json(source), id: "MPREb123")
            #expect(details.needsPlaylist && details.tracks.first?.id == "video123456")
        }
        let plain = try Renderers.album(json(album([credit], type: "ATV")), id: "MPREb123")
        #expect(plain.tracks.first?.id == "video123456")
        let other = try Renderers.album(json(album([credit])), id: "other")
        #expect(other.tracks.first?.id == "video123456")

        let fallback = reply(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{"secondaryContents":{"sectionListRenderer":{"contents":[
          {"musicPlaylistShelfRenderer":{"contents":[\#(row(1))]}}
        ]}}}}}
        """#)
        try await withAPI([reply(album([])), fallback]) { api in
            let page = try await api.page(.album("MPREb123"))
            #expect(page.headerTracks.first?.id == "v1")
            #expect(requests.count == 2)
        }
    }

    @Test func displayAndQueueShareOnlyTheMatchingBatchWhileItIsInFlight() async throws {
        let first = try Renderers.playlistPage(json(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{"secondaryContents":{"sectionListRenderer":{"contents":[
          {"musicPlaylistShelfRenderer":{"contents":[\#(row(1))],"continuations":[{"nextContinuationData":{"continuation":"more"}}]}}
        ]}}}}}
        """#), id: "PL1")
        let next = reply(#"{"continuationContents":{"musicPlaylistShelfContinuation":{"contents":[\#(row(2))]}}}"#)
        try await withAPI([next, next, next]) { api in
            let locale = api.innerTube.currentLocale()
            let gate = CallGate()
            let calls = api.apiCache.batches
            let mask = FieldMasks.playlistContinuation(authenticated: false)
            let key = APICache.Batch(token: "more", endpoint: "browse", mask: mask, locale: locale, identity: nil)
            let inFlight = Task {
                try await calls.value(for: key) {
                    await gate.enter()
                    return try await api.innerTube.continuation("more", authenticated: false, fieldMask: mask, locale: locale)
                }
            }
            await gate.waitUntilEntered()
            // A read of just the IDs must never satisfy a request for playable rows
            _ = try await api.sharedBatch(
                "more", authenticated: false, fieldMask: FieldMasks.videoIdsContinuation(authenticated: false), locale: locale
            )
            #expect(requests.count == 1)
            let display = Task { try await api.loadMore(first) }
            let queue = Task { try await api.loadMore(first) }
            let deadline = ContinuousClock.now + .seconds(2)
            while await calls.waiterCount < 3, ContinuousClock.now < deadline { await Task.yield() }
            #expect(await calls.waiterCount == 3)
            await gate.open()
            _ = try await inFlight.value
            let pages = try await [display.value, queue.value]
            #expect(pages[0] == pages[1] && pages[0].headerTracks.map(\.id) == ["v1", "v2"])
            #expect(requests.count == 2)
            #expect(try await api.loadMore(first) == pages[0])
            #expect(requests.count == 3)
        }
    }

    /// Songs 1 to 3 and an entry that doesn't parse, then going round by a token already read, or by a batch of only
    /// repeats with a new token or none, or stopping at a reply with nothing in it
    private func goingRound(_ way: String, count: String) -> [StubLog.Reply] {
        func rows(_ songs: [Int]) -> String {
            songs.map { row($0).replacing(#""videoId":"v\#($0)""#, with: #""videoId":"v\#($0)","playlistSetVideoId":"S\#($0)""#) }
                .joined(separator: ",")
        }
        func batch(_ rows: String, _ next: String?) -> StubLog.Reply {
            let more = next.map { #","continuations":[{"nextContinuationData":{"continuation":"\#($0)"}}]"# } ?? ""
            return reply(#"{"continuationContents":{"musicPlaylistShelfContinuation":{"contents":[\#(rows)]\#(more)}}}"#)
        }
        let first = reply(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{
          "tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
            {"musicResponsiveHeaderRenderer":{"title":{"simpleText":"L"},"secondSubtitle":{"runs":[{"text":"\#(count)"}]}}}]}}}}],
          "secondaryContents":{"sectionListRenderer":{"contents":[{"musicPlaylistShelfRenderer":{"contents":[\#(rows([1]))],
            "continuations":[{"nextContinuationData":{"continuation":"two"}}]}}]}}}}}
        """#)
        let rest = rows([2, 3]) + #",{"musicResponsiveListItemRenderer":{"playlistItemData":{"playlistSetVideoId":"S4"}}}"#
        guard way != "token" else { return [first, batch(rest, "three"), batch(rows([5]), "two")] }
        guard way != "nothing" else { return [first, batch(rest, "three"), reply("{}")] }
        return [first, batch(rest, "three"), batch(rows([1, 2]), way == "repeats" ? "four" : nil)]
    }

    @Test(arguments: ["token", "repeats", "repeats with no token", "nothing"], ["PL1", "RDCLAK5uy_a"])
    func aPlaylistGoingRoundIsWholeOnlyWithEveryEntryCounted(way: String, id: String) async throws {
        let ids = way == "token" ? ["v1", "v2", "v3", "v5"] : ["v1", "v2", "v3"]
        for (count, whole) in [("\(ids.count + 1) songs", true), ("9 songs", false), ("Playlist", false)] {
            let replies = goingRound(way, count: count)
            // The count is asked for once it goes round
            try await withAPI(replies + [replies[0]]) { api in
                if whole {
                    let songs = try await api.wholePlaylistTracks(id)
                    #expect(songs.map(\.id) == ids)
                } else {
                    let cut = await #expect(throws: PlaylistCutShort.self) { try await api.wholePlaylistTracks(id) }
                    #expect(cut?.tracks.map(\.id) == ids)
                }
                #expect(requests.count == 4)
            }
        }
        try await withAPI(goingRound(way, count: "9 songs")) { api in
            let songs = try await api.playlistTracks(id)
            #expect(songs.map(\.id) == ids, "playing takes what there is")
            #expect(requests.count == 3)
        }
    }

    @Test func aMixGoingRoundHasEnded() async throws {
        try await withAPI(goingRound("token", count: "9 songs")) { api in
            let songs = try await api.wholePlaylistTracks("RDAMVMv1")
            #expect(songs.count == 4)
            #expect(requests.count == 3)
        }
    }

    @Test func aWholePlaylistOutlivesConnectionsLostAtItsFirstMiddleAndLastBatch() async throws {
        func more(_ token: String) -> String { #""continuations":[{"nextContinuationData":{"continuation":"\#(token)"}}]"# }
        let first = reply(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{"secondaryContents":{"sectionListRenderer":{"contents":[
          {"musicPlaylistShelfRenderer":{"contents":[\#(row(1))],\#(more("two"))}}
        ]}}}}}
        """#)
        let middle = reply(#"{"continuationContents":{"musicPlaylistShelfContinuation":{"contents":[\#(row(2))],\#(more("three"))}}}"#)
        let last = reply(#"{"continuationContents":{"musicPlaylistShelfContinuation":{"contents":[\#(row(3))]}}}"#)
        let lost = StubLog.Reply(status: 0, headers: [:], body: Data(), error: URLError(.networkConnectionLost))
        try await withAPI([lost, first, lost, middle, lost, last]) { api in
            let songs = try await api.wholePlaylistTracks("PL1")
            #expect(songs.map(\.id) == ["v1", "v2", "v3"])
            #expect(requests.count == 6)
        }
    }

    @Test func chartContinuationIsFollowedOnceEvenWhenTheServerRepeatsItsToken() async throws {
        let first = reply(browsePage(#"""
            {"musicShelfRenderer":{"contents":[\#(row(1))],"continuations":[{"nextContinuationData":{"continuation":"again"}}]}}
        """#))
        let next = reply(#"""
        {"continuationContents":{"musicShelfContinuation":{"contents":[\#(row(2))],
          "continuations":[{"nextContinuationData":{"continuation":"again"}}]}}}
        """#)
        try await withAPI([first, next]) { api in
            let shelves = try await api.chartShelves(locale: api.innerTube.currentLocale(), reload: false)
            #expect(shelves.sections.first?.itemCount == 1)
            let charts = try await api.page(.charts)
            #expect(charts.sections.first?.itemCount == 2)
            #expect(requests.count == 2)
        }
    }

    @Test func coldAITagAndMarkersSkipVisitorIDAndAITagCachesResult() async throws {
        let aiReply = reply(#"""
        {"playerOverlays":{"playerOverlayRenderer":{"subtitleBadges":[
          {"musicInlineBadgeRenderer":{"icon":{"iconType":"INFO_OUTLINE"},"label":{"runs":[{"text":"AI"}]}}}
        ]}}}
        """#)
        let markersReply = reply(#"{}"#)
        try await withAPI([aiReply, markersReply]) { api in
            #expect(try await api.isAITagged(videoId: "pRIZohFFOMo"))
            #expect(try await api.isAITagged(videoId: "pRIZohFFOMo"))
            let markers = try await api.markers(videoId: "pRIZohFFOMo", includeChapters: false)
            #expect(markers == .empty)
            #expect(requests.map { $0.url?.lastPathComponent } == ["next", "next"], "no visitor_id call and cached AI tag")
        }
    }

    @Test func playlistRadioHarvestsDurationsAndCompletePreservesConcurrentShelfOrder() async throws {
        try await withAPI([reply(radioFixture)]) { api in
            let tracks = try await api.radio(playlistId: "PL1")
            #expect(tracks.count == 3)
            #expect(api.apiCache.duration(for: "pRIZohFFOMo") == 183)
            #expect(api.apiCache.duration(for: "yPYZpwSpKmA") == 204)
        }
        let first = try json(browsePage(#"""
          {"musicShelfRenderer":{"title":{"runs":[{"text":"First"}]},"contents":[\#(row(1))],
            "continuations":[{"nextContinuationData":{"continuation":"tok1"}}]}},
          {"musicShelfRenderer":{"title":{"runs":[{"text":"Second"}]},"contents":[\#(row(2))],
            "continuations":[{"nextContinuationData":{"continuation":"tok2"}}]}}
        """#))
        let batch1 = reply(#"{"continuationContents":{"musicShelfContinuation":{"contents":[\#(row(3))]}}}"#)
        let batch2 = reply(#"{"continuationContents":{"musicShelfContinuation":{"contents":[\#(row(4))]}}}"#)
        try await withAPI([batch1, batch2]) { api in
            let shelves = BrowseShelves(first, context: ItemContext(language: "en"))
            let page = try await api.complete(shelves, title: "Charts", authenticated: false, locale: .english)
            #expect(page.sections.map(\.title) == ["First", "Second"])
            #expect(page.sections.map(\.itemCount) == [2, 2])
            #expect(requests.count == 2)
        }
    }

    @Test func releaseRadar429StopsOfflineWithoutBurningTheArtistsDailySlot() async throws {
        let heard = [Track(id: "t1", title: "t1", artists: [ArtistRef(id: "UC1", name: "A")])]
        let now = try Date("2019-12-15T12:00:00Z", strategy: .iso8601)
        let rateLimited = StubLog.Reply(status: 429, headers: ["Retry-After": "60"], body: Data())

        try await withAPI([rateLimited]) { api in
            let answer = await api.refreshReleaseRadar(ReleaseRadar(), library: nil, sorts: [:], heard: heard, at: now)
            #expect(answer.offline)
            #expect(answer.radar.checked.isEmpty, "a 429 never consumes the artist's daily slot")
            #expect(answer.radar.due(["UC1"], at: now) == ["UC1"])
        }

        // A 429 while reading the first track's date on a first read also stops offline without burning the slot
        let twoTrackAlbum = reply(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{"secondaryContents":{"sectionListRenderer":{"contents":[
          {"musicShelfRenderer":{"contents":[\#(row(1)),\#(row(2))]}}
        ]}}}}}
        """#)
        let oldLastTrack = reply(#"{"microformat":{"microformatDataRenderer":{"publishDate":"2019-09-01"}}}"#)
        try await withAPI([reply(artistFixture), twoTrackAlbum, oldLastTrack, rateLimited]) { api in
            let answer = await api.refreshReleaseRadar(ReleaseRadar(), library: nil, sorts: [:], heard: heard, at: now)
            #expect(answer.offline)
            #expect(answer.radar.checked.isEmpty, "first-track 429 stops offline and keeps the artist due")
        }
    }
}
