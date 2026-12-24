import Foundation
import Testing
@testable import YTMCore

extension NetworkReadTests {
    private func searchResult(_ item: String) -> StubLog.Reply {
        reply(#"""
        {"responseContext":{"visitorData":"from_search"},
         "contents":{"tabbedSearchResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
          {"musicShelfRenderer":{"title":{"simpleText":"Results"},"contents":[\#(item)],
            "continuations":[{"nextContinuationData":{"continuation":"next"}}]}}
        ]}}}}]}}}
        """#)
    }

    @Test func suggestionsCollectAVisitorAndKeepOnlyUsableMatches() async throws {
        let empty = reply(#"{"responseContext":{"visitorData":"from_suggestions"}}"#)
        let matches = reply(#"""
        {"contents":[{"searchSuggestionsSectionRenderer":{"contents":[
            {"searchSuggestionRenderer":{"suggestion":{"runs":[{"text":"radiohead"}]}}}
        ]}}]}
        """#)
        try await withAPI([empty, matches, matches]) { api in
            #expect(await api.suggestions(for: "\n \t").isEmpty)
            #expect(requests.isEmpty)
            #expect(await api.suggestions(for: "radioh").isEmpty)
            let visitor = try await api.innerTube.visitorData()
            #expect(visitor == "from_suggestions")
            #expect(requests.count == 1)
            #expect(await api.suggestions(for: "radioh") == ["radiohead"])
            let hit = await api.suggestions(for: " RADIOH\n") { throw CancellationError() }
            #expect(hit == ["radiohead"])
            let cancelled = await api.suggestions(for: "radiohe") { throw CancellationError() }
            #expect(cancelled.isEmpty && requests.count == 2)
            let mask = FieldMasks.searchSuggestions
            #expect(requests.compactMap { $0.value(forHTTPHeaderField: "X-Goog-FieldMask") } == ["responseContext.visitorData," + mask, mask])
            let oldLocale = await api.suggestions(for: "jazz") {
                _ = api.setContentLocale(language: "ja", region: "JP")
            }
            #expect(oldLocale.isEmpty && requests.count == 2)
            #expect(await api.suggestions(for: "radioh") == ["radiohead"])
            #expect(requests.count == 3)
            #expect(requests.allSatisfy { $0.url?.lastPathComponent == "get_search_suggestions" })
        }
    }

    @Test func searchSharesShelvesInBothDirectionsAndRefreshGoesBackToYouTube() async throws {
        let item = searchResult(row(1))
        try await withAPI(Array(repeating: item, count: 12)) { api in
            let chip = try await api.page(.search("Song", .songs))
            #expect(chip.more == .search(token: "next", stepsLeft: 50))
            #expect(requests.count == 1)
            #expect(try await api.innerTube.visitorData() == "from_search")
            let all = try await api.page(.search(" song "))
            #expect(all.sections.count == 5)
            #expect(requests.count == 6)
            #expect(try await api.page(.search("SONG")) == all)
            #expect(try await api.page(.search("song", .videos)) == chip)
            #expect(requests.count == 6)
            #expect(requests.allSatisfy { $0.url?.lastPathComponent == "search" })
            let refreshed = try await api.page(.search("song"), includePodcasts: true, reload: true)
            #expect(refreshed == all)
            #expect(requests.count == 12)
        }
    }

    @Test func aGridBecomesACarouselOnAllAndKeepsItsContinuationOnTheChip() async throws {
        let title = column(#"{"text":"Discovery"}"#)
        let card = #"{"musicResponsiveListItemRenderer":{"navigationEndpoint":\#(browse("MPREb1", "MUSIC_PAGE_TYPE_ALBUM")),"flexColumns":[\#(title)]}}"#
        try await withAPI(Array(repeating: searchResult(card), count: 6)) { api in
            let all = try await api.page(.search("daft punk"))
            let chip = try await api.page(.search("Daft Punk", .albums))
            guard case .cards(let shelf)? = all.sections.first(where: { $0.title == SearchKind.albums.title }),
                  case .cards(let grid)? = chip.sections.first else {
                Issue.record("Missing album cards")
                return
            }
            #expect(shelf.layout == .carousel && grid.layout == .grid)
            #expect(shelf.cards == grid.cards && grid.title.isEmpty)
            #expect(chip.more == .search(token: "next", stepsLeft: 50))
            #expect(requests.count == 6)
        }
    }

    @Test func aFailedOrEmptyShelfDoesNotHideTheNextAnswer() async throws {
        let success = searchResult(row(2))
        try await withAPI([reply("{}", status: 400), reply("{}"), success, success, success]) { api in
            let route = Route.search("a song", .songs)
            for _ in 0..<2 {
                await #expect(throws: YTMError.self) { try await api.page(route) }
            }
            let found = try await api.page(route)
            #expect(found.sections.first?.itemCount == 1)
            #expect(try await api.page(route) == found)
            #expect(requests.count == 3)
            _ = api.setContentLocale(language: "en", region: "US")
            _ = try await api.page(route)
            api.forgetSavedContentPages()
            _ = try await api.page(route)
            #expect(requests.count == 5)
        }
    }

    @Test func bulkSearchDoesNotPopulateOrEvictInteractiveSearchChips() async throws {
        try await withAPI(Array(repeating: searchResult(row(1)), count: 41)) { api in
            let chip = try await api.page(.search("interactive", .songs))
            for i in 0..<40 {
                #expect(try await api.search("import \(i)", .songs) != nil)
            }
            let cache = api.apiCache.searchShelves
            let locale = api.innerTube.currentLocale()
            for query in ["import 0", "import 39"] {
                #expect(cache.cached(SearchShelfKey(query: query, kind: .songs, locale: locale)) == nil)
            }
            #expect(try await api.page(.search(" Interactive ", .songs)) == chip)
            #expect(try await api.search("interactive", .songs) != nil)
            #expect(requests.count == 41)
        }
    }

    @Test func allWaitsForScrollingAndSharesTheChipsOpenedMeanwhile() async throws {
        let item = searchResult((1...20).map(row).joined(separator: ","))
        try await withAPI(Array(repeating: item, count: 12)) { api in
            let route = Route.search("Song")
            let first = try await api.page(route, includePodcasts: true, deferSearchShelves: true)
            #expect(first.sections.map(\.itemCount) == [20])
            #expect(first.more == .searchShelves(query: "Song"))
            #expect(requests.count == 2)
            _ = try await api.page(.search("song", .albums))
            #expect(requests.count == 3)
            let step = try await api.loadStep(first)
            #expect(step.whole && step.page.more == nil)
            let order: [SearchKind] = [.songs, .videos, .artists, .albums, .playlists]
            #expect(step.page.sections.map(\.title) == order.map(\.title))
            let full = try await api.page(route)
            #expect(step.page == full)
            #expect(requests.count == 6)
            let refreshed = try await api.page(route, includePodcasts: true, reload: true, deferSearchShelves: true)
            #expect(refreshed == step.page)
            #expect(requests.count == 12)
        }
    }

    @Test func otherKindsStillAppearWhenThereAreNoSongs() async throws {
        let empty = #"{"contents":{}}"#
        let rest = Array(repeating: searchResult(row(2)), count: 4)
        // The top result may be asked for after the other kinds
        try await withAPI([reply(empty, mask: FieldMasks.search(nil)), reply(empty)] + rest) { api in
            let page = try await api.page(.search("song"), includePodcasts: true, deferSearchShelves: true)
            #expect(page.more == nil && page.sections.count == 4)
            #expect(page.sections.first?.title == SearchKind.videos.title)
            #expect(requests.count == 6)
        }
    }

    @Test func refreshingAnEmptyShelfDoesNotBringBackItsPreviousResults() async throws {
        let item = searchResult(row(1))
        try await withAPI([item, reply(#"{"contents":{}}"#), item]) { api in
            let route = Route.search("Song", .songs)
            let page = try await api.page(route)
            await #expect(throws: YTMError.self) {
                _ = try await api.page(route, includePodcasts: true, reload: true)
            }
            #expect(try await api.page(route) == page)
            #expect(requests.count == 3)
        }
    }

    @Test func aRefreshWithNoReplyForTheOtherShelvesLeavesOneMoreStep() async throws {
        let songs = Section.tracks(TrackSection(title: "Songs", tracks: [Track(id: "a", title: "Song", artists: [])], mode: .radio))
        let missed = try YTMusic.searchResults("song", first: [songs], remaining: nil, onScroll: true)
        #expect(missed.sections == [songs] && missed.more == .searchShelves(query: "song"))
        let empty = try YTMusic.searchResults("song", first: [songs], remaining: [], onScroll: true)
        #expect(empty.more == nil)
        let eager = try YTMusic.searchResults("song", first: [songs], remaining: nil, onScroll: false)
        #expect(eager.more == nil)
    }

    @Test(arguments: [false, true])
    func aFailedScrollKeepsTheSongsAndCanTryAgain(oneEmptyReply: Bool) async throws {
        let item = searchResult(row(1))
        var failed = Array(repeating: reply("{}", status: 400), count: 4)
        if oneEmptyReply { failed[0] = reply(#"{"contents":{}}"#) }
        let recovered = Array(repeating: item, count: 4)
        try await withAPI([item, item] + failed + recovered) { api in
            let first = try await api.page(.search("song"), includePodcasts: true, deferSearchShelves: true)
            let miss = try await api.loadStep(first)
            #expect(!miss.whole && miss.page == first)
            let next = try await api.loadStep(miss.page)
            #expect(next.whole && next.page.more == nil)
            #expect(next.page.sections.count == 5)
            #expect(requests.count == 10)
        }
    }

    @Test func versionsReuseSuccessfulSearchesWithoutLosingTheArtistCheck() async throws {
        let name = column(#"{"text":"Discovery"}"#)
        let artist = column(#"{"text":"Band","navigationEndpoint":\#(browse("UCband", "MUSIC_PAGE_TYPE_ARTIST"))}"#)
        let song = searchResult(#"{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"take"},"flexColumns":[\#(name),\#(artist)]}}"#)
        let track = Track(id: "base", title: "Discovery", artists: [ArtistRef(id: "UCband", name: "Band")])
        try await withAPI([song, song]) { api in
            let first = try await api.otherVersions(of: track)
            #expect(first.map(\.id) == ["take"])
            #expect(try await api.otherVersions(of: track) == first)
            #expect(requests.count == 2)
        }
    }
}
