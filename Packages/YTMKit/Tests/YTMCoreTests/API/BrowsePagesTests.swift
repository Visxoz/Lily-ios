import Foundation
import Testing
@testable import YTMCore

@Suite struct ExploreTests {
    private func chip(_ name: String, _ params: String, colour: Int) -> String {
        #"{"musicNavigationButtonRenderer":{"buttonText":{"runs":[{"text":"\#(name)"}]},"solid":{"leftStripeColor":\#(colour)},"clickCommand":{"browseEndpoint":{"browseId":"FEmusic_moods_and_genres_category","params":"\#(params)"}}}}"#
    }

    @Test func splitsMoodsFromGenres() throws {
        let page = try json(#"""
        {"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
          {"gridRenderer":{"items":[\#(chip("For you", "x", colour: 0))]}},
          {"gridRenderer":{"items":[\#(chip("Chill", "c", colour: 4288988671)), \#(chip("Focus", "f", colour: 4278190080))]}},
          {"gridRenderer":{"items":[\#(chip("Blues", "b", colour: 4278232339))]}}]}}}}]}}}
        """#)
        let chips = try MoodsAndGenres(page)
        #expect(chips.moods.map(\.title) == ["Chill", "Focus"], "the last two grids, moods first")
        #expect(chips.genres.map(\.id) == ["b"])
        #expect(chips.moods[0].color == 0xA4C5FF)
        #expect(chips.all.map(\.title) == ["Chill", "Focus", "Blues"])
    }

    @Test func refusesAReplyWithoutChips() throws {
        let error = #"{"error":{"code":400,"message":"Request contains an invalid argument."}}"#
        #expect(throws: YTMError.self, "so the session cache doesn't keep it") { try MoodsAndGenres(try json(error)) }
    }

    @Test func findsTrendingAndTopArtists() {
        let song = { (id: String) in Track(id: id, title: id) }
        let sections: [Section] = [
            .tracks(TrackSection(title: "Top songs", tracks: [song("top")], mode: .section, more: .playlist("PLtop"))),
            .tracks(TrackSection(title: "Trending", tracks: [song("trend")], mode: .section, more: .playlist("PLtrend"))),
            .cards(CardSection(title: "Video charts", cards: [
                Card(kind: .playlist, id: "PL100", title: "Top 100 Music Videos"),
                Card(kind: .playlist, id: "OLAKtrend", title: "Trending 20 United Kingdom"),
            ], layout: .carousel)),
            .cards(CardSection(title: "Top artists", cards: [Card(kind: .artist, id: "UCa", title: "A")], layout: .carousel)),
        ]
        let charts = Charts(sections)
        #expect(charts.trendingPlaylistId == "OLAKtrend")
        #expect(charts.trendingTracks.map(\.id) == ["trend"], "the second chart list")
        #expect(charts.artists.map(\.id) == ["UCa"])
    }

    @Test func findsLocalisedTrendingChartByOLAKPrefix() {
        let sections: [Section] = [
            .cards(CardSection(title: "チャート", cards: [
                Card(kind: .playlist, id: "PL100jp", title: "ミュージック ビデオ トップ 100 - 日本"),
                Card(kind: .playlist, id: "OLAK5uy_jp_trend", title: "人気上昇中の曲 - 日本"),
            ], layout: .carousel)),
        ]
        #expect(Charts(sections).trendingPlaylistId == "OLAK5uy_jp_trend")
    }

    @Test func sharesOneFetchAndForgetsFailures() async throws {
        let counter = Counter()
        let cache = CachedReads<String, Int>(limit: 1)
        await #expect(throws: YTMError.self) {
            try await cache.value(for: "en") {
                _ = await counter.next()
                throw YTMError(.network, "Offline")
            }
        }
        let (started, didStart) = AsyncStream.makeStream(of: Void.self)
        let (release, doRelease) = AsyncStream.makeStream(of: Void.self)
        let fetch: @Sendable () async throws -> Int = {
            didStart.yield()
            for await _ in release { break }
            return await counter.next()
        }
        let first = Task { try await cache.value(for: "en", fetch: fetch) }
        for await _ in started { break }
        let second = Task { try await cache.value(for: "en", fetch: fetch) }
        try await Task.sleep(for: .milliseconds(35))
        doRelease.yield()
        let values = try await [first.value, second.value]
        #expect(values == [2, 2], "the failure was not kept, the two callers shared one fetch")
        #expect(try await cache.value(for: "en", fetch: fetch) == 2)
        #expect(await counter.calls == 2)
    }

    @Test func aNewKeyDropsTheCachedValue() async throws {
        let counter = Counter()
        let cache = CachedReads<String, Int>(limit: 1)
        let fetch: @Sendable () async throws -> Int = { await counter.next() }
        #expect(try await cache.value(for: "en", fetch: fetch) == 1)
        #expect(try await cache.value(for: "en", fetch: fetch) == 1)
        #expect(try await cache.value(for: "ja", fetch: fetch) == 2)
        #expect(try await cache.value(for: "ja", fetch: fetch) == 2)
        #expect(try await cache.value(for: "en", fetch: fetch) == 3, "only the latest key is kept")
        #expect(await counter.calls == 3)
    }

    @Test func matchesLibrarysArtistsByIDOrWholeName() {
        let artists = LibraryArtists([
            Card(kind: .artist, id: "UCmortek", title: "MORTEK"), Card(kind: .artist, id: "UCsg", title: "Simon & Garfunkel"),
            Card(kind: .artist, id: "UCtyler", title: "Tyler, The Creator"), Card(kind: .artist, id: "UCbey", title: "Beyoncé"),
            Card(kind: .artist, id: "UCfdc", title: "Fontaines D.C."), Card(kind: .album, id: "MPREb", title: "Jungle"),
        ])
        #expect(artists.credits("NZXT, MORTEK, SIGKO") && artists.credits("mortek & NZXT"), "any of several")
        #expect(artists.credits("Simon & Garfunkel") && artists.credits("Kali Uchis, Tyler, The Creator & SZA"), "a name holding a separator")
        #expect(artists.credits("BEYONCE") && artists.credits("ＢＥＹＯＮＣＥ"), "whatever the case, accents or width")
        #expect(artists.credits("NZXT, & MORTEK") && artists.credits("MORTEK, & NZXT") && !artists.credits(", & "), "an Oxford comma")
        #expect(!artists.credits("Simon") && !artists.credits("Beyoncé Tribute") && !artists.credits(""), "whole names only")
        let video = { (artist: ArtistRef) in Track(id: "v", title: "Video", artists: [ArtistRef(id: nil, name: "Guest"), artist], isVideo: true) }
        #expect(artists.made(video(ArtistRef(id: "UCfdc", name: "Fontaines DC Official"))), "by channel ID")
        #expect(artists.made(video(ArtistRef(id: "UCvevo", name: "Fontaines D.C."))), "else by name, as an uploader's channel")
        #expect(!artists.made(video(ArtistRef(id: "UCjungle", name: "Jungle"))), "artists alone")
        let withSongs = LibraryArtists([Card(kind: .artist, id: "UCmortek", title: "MORTEK")], [ArtistRef(id: "UCtv", name: "TV Girl")])
        #expect(withSongs.made(video(ArtistRef(id: "UCtv", name: "TV Girl Official"))) && withSongs.credits("tv girl"), "a song's artists too")
        let unfollowed = LibraryArtists([], withSongs.credited)
        #expect(!unfollowed.credits("MORTEK") && unfollowed.credits("TV Girl"), "an unfollow drops the artist, the songs' stay")
    }

    @Test func yourArtistsLeadAlbumsWithTheRadarsAndKeepListsToTheirs() {
        let artists = LibraryArtists([Card(kind: .artist, id: "UCair", title: "Air")])
        let radar = [Card(kind: .album, id: "r", title: "New", subtitle: "Album • Air • 2026"), Card(kind: .album, id: "a", title: "Talkie Walkie")]
        let video = { (id: String, artist: String) in Track(id: id, title: id, artists: [ArtistRef(id: nil, name: artist)], isVideo: true) }
        let albums = [
            Card(kind: .album, id: "a", title: "Talkie Walkie", subtitle: "Album • AIR • 2004"),
            Card(kind: .album, id: "b", title: "Colors", subtitle: "Single • Beck"),
            Card(kind: .playlist, id: "PL", title: "Released", subtitle: "Playlist"),
        ]
        let page = Page(sections: [
            .cards(CardSection(title: "New albums & singles", cards: albums, layout: .carousel)),
            .cards(CardSection(title: "Music videos", cards: [Card(song: video("s", "Beck"))], layout: .carousel)),
            .tracks(TrackSection(title: "New music videos", tracks: (0..<30).map { video("t\($0)", $0 == 25 ? "Air" : "Jungle") }, mode: .radio)),
        ])
        #expect(ids(page.releases(keepingTo: YourReleases(radar: radar, artists: artists))) == [["r", "a", "PL"], [], ["t25"]], "an emptied list stays for its message")
        #expect(ids(page.releases(keepingTo: YourReleases(radar: [], artists: nil))) == [["PL"], []], "albums stay with what is no artist's, Explore's videos go")
        let videosAlone = Page(sections: [page.sections[2]])
        #expect(ids(videosAlone.releases(keepingTo: YourReleases(radar: [], artists: nil))) == [[]], "without albums its header keeps the menu")
        let emptied = Page(sections: [.cards(CardSection(title: "New albums & singles", cards: Array(albums.prefix(2)), layout: .carousel))])
        #expect(ids(emptied.releases(keepingTo: YourReleases(radar: [], artists: artists))) == [["a"]])
        #expect(ids(emptied.releases(keepingTo: YourReleases(radar: [], artists: nil))) == [[]], "an emptied album list stays for its header")
        let everyone = ids(page.releases(keepingTo: nil))
        #expect(everyone.prefix(2) == [["a", "b", "PL"], ["s"]] && everyone[2] == (0..<YTMusic.shelfLimit).map { "t\($0)" }, "videos cut to a shelf")
        let routes: [Route] = [.explore, .newReleases, .browse(id: YTMusic.newAlbumsId, params: nil), .browse(id: YTMusic.newVideosId, params: nil)]
        #expect(routes.allSatisfy(\.listsNewReleases) && !Route.browse(id: Charts.browseId, params: nil).listsNewReleases)
    }

    @Test func readsExploreFeedByKindAndRouteAcrossLanguages() {
        let episode = Track(id: "ep1", title: "Episode 1", episode: "1d ago")
        let song = Track(id: "tr1", title: "Trending Song")
        let album = Card(kind: .album, id: "MPREb1", title: "New LP")
        let otherAlbum = Card(kind: .album, id: "MPREb2", title: "Other LP")
        let genre = Card(kind: .genre, id: "ggMP", title: "Chill", color: 0xA4C5FF)
        let video = Card(kind: .song, id: "vid1", title: "Video")
        let sections: [Section] = [
            .cards(CardSection(title: "新作アルバムとシングル", cards: [album], layout: .carousel, more: .browse(id: YTMusic.newAlbumsId, params: nil))),
            .cards(CardSection(title: "ムードとジャンル", cards: [genre], layout: .chips, more: .moodsAndGenres)),
            .tracks(TrackSection(title: "人気のエピソード", tracks: [episode], mode: .section, more: .browse(id: "FEmusic_top_non_music_audio_episodes", params: nil))),
            .tracks(TrackSection(title: "急上昇", tracks: [song], mode: .section, more: .playlist("OLAKtrend"))),
            .cards(CardSection(title: "新着ミュージック ビデオ", cards: [video], layout: .carousel, more: .browse(id: YTMusic.newVideosId, params: nil))),
            .cards(CardSection(title: "おすすめ", cards: [otherAlbum], layout: .carousel)),
        ]
        let feed = ExploreFeed(sections)
        #expect(feed.trending.map(\.id) == ["tr1"], "skips episode shelves and matches by playlist route")
        #expect(feed.albums.map(\.id) == ["MPREb1"], "prefers the new releases shelf without mixing duplicates")
        #expect(feed.genres.map(\.id) == ["ggMP"])

        let unlinked = ExploreFeed([
            .tracks(TrackSection(title: "Unlinked", tracks: [song], mode: .section)),
            .cards(CardSection(title: "Unlinked albums", cards: [otherAlbum], layout: .carousel)),
            .cards(CardSection(title: "Unlinked genres", cards: [genre], layout: .chips)),
        ])
        #expect(unlinked.trending.map(\.id) == ["tr1"])
        #expect(unlinked.albums.map(\.id) == ["MPREb2"])
        #expect(unlinked.genres.map(\.id) == ["ggMP"])

        let empty = ExploreFeed([.tracks(TrackSection(title: "Episodes", tracks: [episode], mode: .section))])
        #expect(empty.trending.isEmpty && empty.albums.isEmpty && empty.genres.isEmpty)
    }

    @Test func exploreFeedRequiresMatchingCardKindsAndAcceptsNewReleasesRoute() {
        let firstAlbum = Card(kind: .album, id: "MPREb1", title: "First LP")
        let linkedAlbum = Card(kind: .album, id: "MPREb2", title: "New Releases LP")
        let video = Card(kind: .song, id: "vid1", title: "Music Video")
        let playlist = Card(kind: .playlist, id: "PL1", title: "Mood Playlist")
        let genre = Card(kind: .genre, id: "ggMP", title: "Jazz", color: 0xA4C5FF)

        // Accepts .newReleases and parameterized newAlbumsId routes when they hold albums
        let byNewReleases = ExploreFeed([
            .cards(CardSection(title: "Other", cards: [firstAlbum], layout: .carousel)),
            .cards(CardSection(title: "New", cards: [linkedAlbum], layout: .carousel, more: .newReleases)),
        ])
        #expect(byNewReleases.albums.map(\.id) == ["MPREb2"])

        let byParams = ExploreFeed([
            .cards(CardSection(title: "Other", cards: [firstAlbum], layout: .carousel)),
            .cards(CardSection(title: "New", cards: [linkedAlbum], layout: .carousel, more: .browse(id: YTMusic.newAlbumsId, params: "p"))),
        ])
        #expect(byParams.albums.map(\.id) == ["MPREb2"])

        // Skips route-matched shelves that lack the right card kind and falls back to real ones
        let mismatchedRoutes = ExploreFeed([
            .cards(CardSection(title: "New videos", cards: [video], layout: .carousel, more: .newReleases)),
            .cards(CardSection(title: "Empty new", cards: [], layout: .carousel, more: .browse(id: YTMusic.newAlbumsId, params: nil))),
            .cards(CardSection(title: "Moods playlists", cards: [playlist], layout: .carousel, more: .moodsAndGenres)),
            .cards(CardSection(title: "Albums", cards: [firstAlbum], layout: .carousel)),
            .cards(CardSection(title: "Genres", cards: [genre], layout: .chips)),
        ])
        #expect(mismatchedRoutes.albums.map(\.id) == ["MPREb1"])
        #expect(mismatchedRoutes.genres.map(\.id) == ["ggMP"])

        // Deduplicates cards flattened across multiple shelves
        let charts = Charts([
            .cards(CardSection(title: "Top artists", cards: [Card(kind: .artist, id: "UC1", title: "A"), Card(kind: .artist, id: "UC2", title: "B")], layout: .carousel)),
            .cards(CardSection(title: "More artists", cards: [Card(kind: .artist, id: "UC1", title: "A"), Card(kind: .artist, id: "UC3", title: "C")], layout: .carousel)),
        ])
        #expect(charts.artists.map(\.id) == ["UC1", "UC2", "UC3"])
    }
}

private actor Counter {
    var calls = 0

    func next() -> Int {
        calls += 1
        return calls
    }
}

private func ids(_ page: Page) -> [[String]] {
    page.sections.map { section in
        switch section {
        case .cards(let list): list.cards.map(\.id)
        case .tracks(let list): list.tracks.map(\.id)
        }
    }
}

@Suite struct LibraryPagesTests {
    private let albumTile = #"""
    {"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"Discovery"}]},
      "subtitle":{"runs":[{"text":"Album"},{"text":" • "},{"text":"Daft Punk","navigationEndpoint":{"browseEndpoint":{"browseId":"UCdp"}}},{"text":" • "},{"text":"2001"}]},
      "navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_d","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ALBUM"}}}}}}
    """#

    @Test func readsFirstAndLaterPages() throws {
        let first = try json(#"""
        {"continuationContents":{"sectionListContinuation":{"contents":[
          {"itemSectionRenderer":{"contents":[]}},
          {"gridRenderer":{"items":[\#(albumTile)],"continuations":[{"nextContinuationData":{"continuation":"MORE"}}]}}]}}}
        """#)
        let shelf = LibraryList.shelf(in: first)
        #expect(Renderers.continuation(shelf) == "MORE")
        let albums = Renderers.cards(LibraryList.items(shelf))
        #expect(albums.count == 1)
        #expect(albums.first?.kind == .album && albums.first?.subtitle == "Album • Daft Punk • 2001")

        let later = try json(#"{"continuationContents":{"musicShelfContinuation":{"contents":[\#(row(1)), \#(row(2))]}}}"#)
        let rows = LibraryList.shelf(in: later)
        #expect(Renderers.tracks(LibraryList.items(rows)).count == 2 && Renderers.continuation(rows) == nil)
    }

    @Test func mapsRoutes() {
        for list in LibraryList.allCases {
            #expect(LibraryList(list.route) == list)
        }
        #expect(LibraryList(.library) == nil)
    }

    @Test func pinsLeadLibraryInTheOrderPinned() throws {
        let playlists = ["a", "b"].map { Card(kind: .playlist, id: $0, title: "Listed \($0)") }
        let albums = Section.cards("Albums", [Card(kind: .album, id: "b", title: "Album b")], layout: .grid)
        let page = Page(sections: [Section.cards("Playlists", playlists, layout: .grid), albums].compactMap(\.self))
        let song = Card(kind: .song, id: "v", title: "Song")
        let pins = [
            song, Card(kind: .album, id: "b", title: "Pinned b"), Card(kind: .playlist, id: "a", title: "Old name"),
            Card(kind: .playlist, id: "gone", title: ""),
        ]
        guard case .cards(let row) = try #require(page.pinnedSection(pins)) else { throw YTMError(.parse, "not cards") }
        #expect(row.title == "Pinned" && row.cards.map(\.title) == ["Song", "Album b", "Listed a"], "Library's own card where it lists one")
        #expect(page.pinnedSection([]) == nil)
        #expect(page.pinnedSection([Card(kind: .playlist, id: "gone", title: "")]) == nil, "an untitled pin Library doesn't list")
    }

    @Test func sortsWholeListsOfAlbums() {
        func album(_ id: String, _ subtitle: String) -> Card { Card(kind: .album, id: id, title: "Album \(id)", subtitle: subtitle) }
        let albums = [
            album("c", "Album • 2015"), album("d", "EP • Tame Impala • 2019"), album("a", "Single • Beck"),
            album("b", "Album • Tame Impala • 2015"), album("e", "Album • air • 1998"), album("h", "Album • BEYONCE • 2016"),
            Card(kind: .playlist, id: "p", title: "Mix", subtitle: "Playlist • Zed"), album("g", "Single • Beyoncé"),
        ]
        let page = YTMusic.cardsPage(PageHeader(title: "Albums"), albums)
        #expect(
            ids(page.sorted([.albums: .artist], on: .libraryAlbums)) == [["e", "a", "g", "h", "b", "d", "p", "c"]],
            "by artist whatever the case or accents, then title, with no artist last; a stray card too"
        )
        #expect(
            ids(page.sorted([.albums: .year], on: .libraryUploadedAlbums)) == [["d", "h", "b", "c", "e", "a", "g", "p"]],
            "newest first, then by artist with none named last, then undated by artist"
        )
        #expect(ids(page.sorted([.albums: .title], on: .libraryAlbums)) == [["a", "b", "c", "d", "e", "g", "h", "p"]])
        #expect(ids(page.sorted([.albums: .added, .artists: .title], on: .libraryAlbums)) == [albums.map(\.id)], "as YouTube sent them")
        #expect(ids(page.sorted([.albums: .title], on: .libraryArtists)) == [albums.map(\.id)], "another list's order")
    }

    @Test func sortsLibrarysWholeSectionsEachByItsOwnList() {
        let liked = Card(kind: .playlist, id: BuiltInPlaylist.likedMusic, title: "Liked music")
        let playlists = [liked] + ["Zed", "alpha", "Beta"].map { Card(kind: .playlist, id: $0, title: $0) }
        let artists = ["Yes", "ABBA"].map { Card(kind: .artist, id: $0, title: $0) }
        let songs = [
            Track(id: "2", title: "Song", artists: [ArtistRef(id: nil, name: "Muse")]),
            Track(id: "1", title: "Song", artists: [ArtistRef(id: nil, name: "Blur")]),
            Track(id: "3", title: "Anthem"),
        ]
        let page = Page(sections: [
            Section.cards(LibraryList.playlists.title, playlists, layout: .grid),
            Section.cards(LibraryList.artists.title, artists, layout: .grid, more: .libraryArtists),
            Section.tracks(LibraryList.songs.title, songs, mode: .section),
        ].compactMap(\.self))
        let sorted = ids(page.sorted([.playlists: .title, .artists: .title, .songs: .artist], on: .library))
        #expect(sorted[0] == [BuiltInPlaylist.likedMusic, "alpha", "Beta", "Zed"], "Liked music still leads")
        #expect(sorted[1] == ["Yes", "ABBA"], "a preview cut short keeps the order fetched")
        #expect(sorted[2] == ["1", "2", "3"], "by artist, none named last")
        #expect(ids(page.sorted([.songs: .title], on: .library))[2].first == "3")
        var loading = Page(sections: [Section.tracks("", songs, mode: .section)].compactMap(\.self), more: .tracks(token: "t"))
        #expect(ids(loading.sorted([.songs: .artist], on: .librarySongs)) == [["2", "1", "3"]], "songs still loading keep the order fetched")
        loading.more = nil
        #expect(ids(loading.sorted([.songs: .artist], on: .librarySongs)) == [["1", "2", "3"]], "then sort once whole")
    }

    @Test func listSortsPutMissingValuesLastAndReverseWhole() {
        func song(_ id: String, _ album: (String, Int)?, _ duration: Int?) -> Track {
            Track(id: id, title: id, album: album.map { AlbumRef(id: "", name: $0.0) }, duration: duration, trackNumber: album?.1)
        }
        var page = Page(sections: [Section.tracks("", [
            song("a", ("Beta", 2), 200), song("b", nil, nil), song("c", ("alpha", 1), 100), song("d", ("Beta", 1), 200),
        ], mode: .section)].compactMap(\.self))
        func order(_ by: LibrarySort, reversed: Bool = false) -> String {
            ids(page.sorted(ListSort(id: "PL", by: by, reversed: reversed)))[0].joined()
        }
        #expect(order(.added) == "abcd")
        #expect(order(.added, reversed: true) == "dcba")
        #expect(order(.album) == "cdab")
        #expect(order(.duration) == "cadb", "ties keep the list's order")
        #expect(order(.duration, reversed: true) == "bdac")
        page.more = .tracks(token: "t")
        #expect(order(.album) == "abcd", "still loading")
    }

    @Test func namesTheLetterReachedOnlyInAlphabeticalLists() {
        let songs = [
            Track(id: "1", title: "Ärger", artists: [ArtistRef(id: nil, name: "Muse")]),
            Track(id: "2", title: "99 Problems"),
            Track(id: "3", title: "zebra", artists: [ArtistRef(id: nil, name: "Blur")]),
        ]
        var page = Page(sections: [Section.tracks("", songs, mode: .section)].compactMap(\.self))
        #expect(page.letter(at: 0, sorts: [.songs: .title], on: .librarySongs) == "A", "accents and case folded")
        #expect(page.letter(at: 0.5, sorts: [.songs: .title], on: .librarySongs) == "#", "a number")
        #expect(page.letter(at: 1, sorts: [.songs: .title], on: .librarySongs) == "Z", "the end is the last row")
        #expect(page.letter(at: 0, sorts: [.songs: .artist], on: .librarySongs) == "M")
        #expect(page.letter(at: .nan, sorts: [.songs: .title], on: .librarySongs) == nil)
        #expect(page.letter(at: 0, sorts: [.songs: .added], on: .librarySongs) == nil, "YouTube's order has no letters")
        #expect(page.letter(at: 0, sorts: [.songs: .title], on: .playlist("PL")) == nil, "a playlist's own order")
        page.more = .tracks(token: "t")
        #expect(page.letter(at: 0, sorts: [.songs: .title], on: .librarySongs) == nil, "still loading")
    }

    @Test func offersOnPreviewsOnlyTheSortsThatOrderThem() {
        #expect(LibraryList.albums.sorts(whole: true, chosen: .added) == [.added, .title, .artist, .year])
        #expect(LibraryList.albums.sorts(whole: false, chosen: .added) == [.added, .title], "YouTube's orders")
        #expect(LibraryList.albums.sorts(whole: false, chosen: .year) == [.added, .title, .year], "the one chosen stays ticked")
        #expect(LibraryList.playlists.sorts(whole: false, chosen: .added) == [.added], "so no menu")
    }

    @Test func buildsTodaysRecentlyAddedTokens() {
        let tokens: [LibraryList: String] = [
            .playlists: "4qmFsgIrEhdGRW11c2ljX2xpa2VkX3BsYXlsaXN0cxoQZ2dNR0tnUUlBQkFCb0FZQg%3D%3D",
            .albums: "4qmFsgIoEhRGRW11c2ljX2xpa2VkX2FsYnVtcxoQZ2dNR0tnUUlBQkFCb0FZQg%3D%3D",
            .artists: "4qmFsgIyEh5GRW11c2ljX2xpYnJhcnlfY29ycHVzX2FydGlzdHMaEGdnTUdLZ1FJQUJBQm9BWUI%3D",
            .songs: "4qmFsgIoEhRGRW11c2ljX2xpa2VkX3ZpZGVvcxoQZ2dNR0tnUUlBQkFCb0FZQg%3D%3D",
            .podcasts: "4qmFsgI0EiRGRW11c2ljX2xpYnJhcnlfbm9uX211c2ljX2F1ZGlvX2xpc3QaDGdnTUdLZ1FJQUJBQg%3D%3D",
        ]
        for (list, token) in tokens {
            #expect(list.token(.added) == token)
            #expect(list.token(.artist) == token && list.token(.year) == token, "sorted on the phone")
        }
    }

    @Test func asksYouTubeForAToZWhereItKnowsHow() throws {
        // The params as text, inside field 3 of field 80226972
        func params(_ token: String) throws -> String {
            let outer = try #require(Data(base64Encoded: token.replacingOccurrences(of: "%3D", with: "=")))
            let fields = try #require(Protobuf.fields(of: [UInt8](outer)[...]))
            let browse = try #require(Protobuf.bytes(80_226_972, in: fields))
            let inner = try #require(Protobuf.fields(of: browse))
            return String(decoding: try #require(Protobuf.bytes(3, in: inner)), as: UTF8.self)
        }
        for list in [LibraryList.albums, .artists, .songs] {
            #expect(try params(list.token(.title)) == "ggMGKgQIARAAoAYB", "ytmusicapi's a_to_z with the list's own tail")
        }
        #expect(LibraryList.playlists.token(.title) == LibraryList.playlists.token(.added))
        #expect(LibraryList.podcasts.token(.title) == LibraryList.podcasts.token(.added))
    }

    @Test func pagesPinAsCards() throws {
        var header = PageHeader(title: "Currents", subtitle: "Tame Impala", thumbnail: "https://lh3.googleusercontent.com/a=w544-h544-l90-rj")
        let album = try #require(Card(pinning: .album("MPREb1"), header))
        #expect(album.kind == .album && album.id == "MPREb1" && album.thumbnail == "https://lh3.googleusercontent.com/a=w240-h240-l80-rj")
        #expect(Card(pinning: .podcast("PLshow"), header)?.route == .podcast("PLshow"))
        header.banner = true
        header.thumbnail = "https://lh3.googleusercontent.com/b=w1440-h600-p-l90-rj"
        #expect(Card(pinning: .artist("UC1"), header)?.thumbnail == header.thumbnail, "a banner keeps its shape")
        header.artistId = "UC2"
        #expect(Card(pinning: .artist("UC1"), header)?.artist == ArtistRef(id: "UC2", name: "Currents"), "by its own ID, not an alias")
        #expect(Card(pinning: .library, header) == nil)
        header.title = ""
        #expect(Card(pinning: .playlist("PL1"), header) == nil, "not loaded yet")
    }

    private func likedPage(rows: [String], more: Bool) -> String {
        let trailing = more ? #",{"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"T"}}}}"# : ""
        return #"""
        {"contents":{"twoColumnBrowseResultsRenderer":{
          "tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[{"musicResponsiveHeaderRenderer":{
            "title":{"runs":[{"text":"Liked music"}]},
            "secondSubtitle":{"runs":[{"text":"1,234 songs"},{"text":" • "},{"text":"70+ hours"}]},
            "thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://www.gstatic.com/youtube/media/ytm/images/pbg/liked-music@576.png","width":576}]}}}}}]}}}}],
          "secondaryContents":{"sectionListRenderer":{"contents":[{"musicPlaylistShelfRenderer":{"contents":[\#(rows.joined(separator: ","))\#(trailing)]}}]}}}}}
        """#
    }

    @Test func countsLikedMusic() throws {
        let long = try #require(LibraryList.likedMusicCard(try json(likedPage(rows: [row(1)], more: true))))
        #expect(long.id == "LM" && long.title == "Liked music")
        #expect(long.subtitle == "Auto playlist • 1,234 songs", "the header's count when not all are listed")
        #expect(long.thumbnail == "https://www.gstatic.com/youtube/media/ytm/images/pbg/liked-music@576.png")

        let short = try #require(LibraryList.likedMusicCard(try json(likedPage(rows: [row(1), row(2)], more: false))))
        #expect(short.subtitle == "Auto playlist • 2 songs", "the songs listed when they all are")

        #expect(LibraryList.likedMusicCard(try json("{}")) == nil)
    }
}

@Suite struct HistoryPageTests {
    @Test func joinsEveryDaysShelf() throws {
        let page = try json(#"""
        {"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
          {"musicShelfRenderer":{"title":{"runs":[{"text":"Today"}]},"contents":[\#(row(1)), \#(row(2))]}},
          {"musicShelfRenderer":{"title":{"runs":[{"text":"Yesterday"}]},"contents":[\#(row(3))]}}]}}}}]}}}
        """#)
        #expect(YTMusic.historyTracks(in: page).map(\.id) == ["v1", "v2", "v3"])
        #expect(YTMusic.historyTracks(in: try json("{}")).isEmpty)
    }

    @Test func eachRowKeepsItsRemovalToken() throws {
        let menu = #"""
        "menu":{"menuRenderer":{"items":[
          {"menuServiceItemRenderer":{"icon":{"iconType":"QUEUE_PLAY_NEXT"},"serviceEndpoint":{"queueAddEndpoint":{}}}},
          {"menuServiceItemRenderer":{"icon":{"iconType":"REMOVE_FROM_HISTORY"},"serviceEndpoint":{"feedbackEndpoint":{"feedbackToken":"T1"}}}}]}}
        """#
        let removable = #"{"musicResponsiveListItemRenderer":{\#(menu),"playlistItemData":{"videoId":"v1"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Song 1"}]}}}]}}"#
        let page = try json(#"""
        {"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
          {"musicShelfRenderer":{"contents":[\#(removable), \#(row(2))]}}]}}}}]}}}
        """#)
        let tracks = YTMusic.historyTracks(in: page)
        #expect(tracks.map(\.historyToken) == ["T1", nil])
        #expect(YTMusic.feedbackToken("AB9zfp-_+/=") == "AB9zfp-_+/=")
        #expect(YTMusic.feedbackToken("A\"B") == nil && YTMusic.feedbackToken("") == nil && YTMusic.feedbackToken(nil) == nil)
        #expect(YTMusic.feedbackToken(String(repeating: "A", count: 1_025)) == nil, "too long")

        var history = Page(header: PageHeader(title: "History"), sections: [.tracks(TrackSection(title: "", tracks: tracks, mode: .section))])
        let removed = history.takeHistoryRow("T1")
        let taken = try #require(removed)
        #expect(taken.at == 0 && history.headerTracks.map(\.id) == ["v2"])
        let gone = history.takeHistoryRow("T1")
        #expect(gone == nil)
        let back = history.putHistoryRow(taken.track, at: taken.at)
        let twice = history.putHistoryRow(taken.track, at: taken.at)
        #expect(back == 0 && twice == nil, "never twice")
        #expect(history.headerTracks.map(\.id) == ["v1", "v2"])
    }

    @Test func onlyAnAnswerSayingSoIsARefusal() throws {
        #expect(YTMusic.feedbackProcessed(try json(#"{"feedbackResponses":[{"isProcessed":true}]}"#)))
        #expect(YTMusic.feedbackProcessed(try json("{}")))
        #expect(!YTMusic.feedbackProcessed(try json(#"{"feedbackResponses":[{"isProcessed":false}]}"#)))
    }
}

@Suite struct ScopedSearchTests {
    private func response(_ tabs: String) -> String {
        #"{"contents":{"tabbedSearchResultsRenderer":{"tabs":[\#(tabs)]}}}"#
    }

    private func tab(selected: Bool, _ shelves: String) -> String {
        #"{"tabRenderer":{"selected":\#(selected),"content":{"sectionListRenderer":{"contents":[\#(shelves)]}}}}"#
    }

    @Test func readsTheSelectedScopeShelfByShelf() throws {
        func card(_ id: String, _ pageType: String) -> String {
            #"{"musicResponsiveListItemRenderer":{"navigationEndpoint":\#(browse(id, pageType)),"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"\#(id)"}]}}}]}}"#
        }
        let songs = #"{"musicShelfRenderer":{"title":{"runs":[{"text":"Songs"}]},"contents":[\#(row(1))]}}"#
        let albums = #"{"musicShelfRenderer":{"title":{"runs":[{"text":"Albums"}]},"contents":[\#(card("MPREb_a", "MUSIC_PAGE_TYPE_ALBUM"))]}}"#
        let artists = #"{"musicShelfRenderer":{"title":{"runs":[{"text":"Artists"}]},"contents":[\#(card("MPLAUCa", "MUSIC_PAGE_TYPE_LIBRARY_ARTIST"))]}}"#
        let other = #"{"musicShelfRenderer":{"title":{"runs":[{"text":"Elsewhere"}]},"contents":[\#(row(9))]}}"#
        let page = try YTMusic.scopedPage(
            try json(response(tab(selected: false, other) + "," + tab(selected: true, [songs, albums, artists].joined(separator: ",")))),
            query: "q", language: "en"
        )
        guard page.sections.count == 3, case .tracks(let tracks) = page.sections[0], case .cards(let albumCards) = page.sections[1],
              case .cards(let artistCards) = page.sections[2]
        else {
            Issue.record("expected a song shelf then two card shelves")
            return
        }
        #expect(tracks.title == "Songs" && tracks.tracks.map(\.id) == ["v1"] && tracks.mode == .radio)
        #expect(albumCards.title == "Albums" && albumCards.cards.map(\.id) == ["MPREb_a"])
        #expect(artistCards.title == "Artists" && artistCards.cards.map(\.id) == ["UCa"] && artistCards.cards.map(\.kind) == [.artist])
        #expect(page.more == nil)
        #expect(throws: YTMError.self) { try YTMusic.scopedPage(try json(response(tab(selected: true, ""))), query: "q", language: "en") }
        let bare = #"{"musicShelfRenderer":{"title":{"runs":[{"text":"Songs"}]},"contents":[]}}"#
        #expect(throws: YTMError.self, "every shelf empty") {
            try YTMusic.scopedPage(try json(response(tab(selected: true, bare))), query: "q", language: "en")
        }
    }

    @Test func librarySortMatchesFoundationCollationForNonDecomposableAndNumericTitles() {
        let names = [
            "Item 10", "Item 2", "Straße", "Strasse", "Æther", "Aether",
            "Beyoncé", "BEYONCE", "øslo", "oslo", "İstanbul", "Istanbul", "Alpha", "",
        ]
        let tracks = names.enumerated().map { index, title in
            Track(id: "v\(index)", title: title, artists: [ArtistRef(id: nil, name: title)])
        }
        let page = Page(sections: [.tracks(TrackSection(title: "Songs", tracks: tracks, mode: .section))])
        let sortedByTitle = page.sorted(ListSort(id: "t", by: .title, reversed: false))
        guard case .tracks(let shown)? = sortedByTitle.sections.first else {
            Issue.record("expected track section")
            return
        }
        let locale = Locale.current
        let expected = tracks.enumerated().sorted { a, b in
            let order = a.element.title.compare(
                b.element.title,
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive, .numeric],
                locale: locale
            )
            return order == .orderedSame ? a.offset < b.offset : order == .orderedAscending
        }
        .map(\.element.id)
        #expect(shown.tracks.map(\.id) == expected)
    }

    @Test func onlyLibraryAndUploadsAreScoped() {
        #expect(SearchKind.allCases.filter(\.scoped) == [.library, .uploads])
    }
}
