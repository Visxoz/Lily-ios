import Foundation
import Testing
@testable import YTMCore

@Suite struct SortTests {
    private func trackIDs(_ page: Page) -> [String] {
        guard case .tracks(let shown)? = page.sections.first else { return [] }
        return shown.tracks.map(\.id)
    }

    private func cardIDs(_ page: Page) -> [String] {
        guard case .cards(let shown)? = page.sections.first else { return [] }
        return shown.cards.map(\.id)
    }

    @Test func librarySongsSortByAllKeysAndReverse() {
        let tracks = [
            Track(id: "a", title: "Zebra", artists: [ArtistRef(id: nil, name: "Muse")], album: AlbumRef(id: "al2", name: "Beta"), duration: 240, trackNumber: 2),
            Track(id: "b", title: "alpha", artists: [], album: nil, duration: nil, trackNumber: nil),
            Track(id: "c", title: "Beta", artists: [ArtistRef(id: nil, name: "Blur")], album: AlbumRef(id: "al1", name: "alpha"), duration: 180, trackNumber: 1),
            Track(id: "d", title: "Gamma", artists: [ArtistRef(id: nil, name: "Blur")], album: AlbumRef(id: "al2", name: "Beta"), duration: 240, trackNumber: 1),
        ]
        let page = Page(sections: [.tracks(TrackSection(title: "Songs", tracks: tracks, mode: .section))])

        #expect(trackIDs(page.sorted([.songs: .title], on: .librarySongs)) == ["b", "c", "d", "a"])
        #expect(trackIDs(page.sorted([.songs: .title], reversed: [.songs], on: .librarySongs)) == ["a", "d", "c", "b"])
        #expect(trackIDs(page.sorted([.songs: .artist], on: .librarySongs)) == ["c", "d", "a", "b"])
        #expect(trackIDs(page.sorted([.songs: .artist], reversed: [.songs], on: .librarySongs)) == ["b", "a", "d", "c"])
        #expect(trackIDs(page.sorted([.songs: .album], on: .librarySongs)) == ["c", "d", "a", "b"])
        #expect(trackIDs(page.sorted([.songs: .album], reversed: [.songs], on: .librarySongs)) == ["b", "a", "d", "c"])
        #expect(trackIDs(page.sorted([.songs: .duration], on: .librarySongs)) == ["c", "a", "d", "b"])
        #expect(trackIDs(page.sorted([.songs: .duration], reversed: [.songs], on: .librarySongs)) == ["b", "d", "a", "c"])
        // Reversing default added order flips the whole list even when sorts is empty
        #expect(trackIDs(page.sorted([:], reversed: [.songs], on: .librarySongs)) == ["d", "c", "b", "a"])
        #expect(trackIDs(page.sorted([.songs: .added], reversed: [.songs], on: .librarySongs)) == ["d", "c", "b", "a"])
    }

    @Test func libraryAlbumsAndPlaylistsHandleReversingAndLikedMusicPin() {
        let albums = [
            Card(kind: .album, id: "a", title: "Oldest", subtitle: "Album • Muse • 2001"),
            Card(kind: .album, id: "b", title: "Newest", subtitle: "Album • Blur • 2023"),
            Card(kind: .album, id: "c", title: "No Artist", subtitle: "Album • 2015"),
            Card(kind: .album, id: "d", title: "Undated", subtitle: "Single • Air"),
        ]
        let albumPage = YTMusic.cardsPage(PageHeader(title: "Albums"), albums)
        #expect(cardIDs(albumPage.sorted([.albums: .year], on: .libraryAlbums)) == ["b", "c", "a", "d"])
        #expect(cardIDs(albumPage.sorted([.albums: .year], reversed: [.albums], on: .libraryAlbums)) == ["d", "a", "c", "b"])
        #expect(cardIDs(albumPage.sorted([.albums: .artist], on: .libraryAlbums)) == ["d", "b", "a", "c"])
        #expect(cardIDs(albumPage.sorted([.albums: .artist], reversed: [.albums], on: .libraryAlbums)) == ["c", "a", "b", "d"])

        // Liked music stays pinned at the front for every sort and direction
        let liked = Card(kind: .playlist, id: BuiltInPlaylist.likedMusic, title: "Liked music")
        let playlists = [
            liked,
            Card(kind: .playlist, id: "z", title: "Zed"),
            Card(kind: .playlist, id: "a", title: "alpha"),
            Card(kind: .playlist, id: "b", title: "Beta"),
        ]
        let playlistPage = YTMusic.cardsPage(PageHeader(title: "Playlists"), playlists)
        #expect(cardIDs(playlistPage.sorted([.playlists: .title], on: .libraryPlaylists)) == [BuiltInPlaylist.likedMusic, "a", "b", "z"])
        #expect(cardIDs(playlistPage.sorted([.playlists: .title], reversed: [.playlists], on: .libraryPlaylists)) == [BuiltInPlaylist.likedMusic, "z", "b", "a"])
        #expect(cardIDs(playlistPage.sorted([:], reversed: [.playlists], on: .libraryPlaylists)) == [BuiltInPlaylist.likedMusic, "b", "a", "z"])
    }

    @Test func listSortWorksForTracksAndCards() {
        let tracks = [
            Track(id: "t1", title: "Same", artists: [ArtistRef(id: nil, name: "Blur")], album: AlbumRef(id: "a", name: "Parklife"), duration: 200, trackNumber: 3),
            Track(id: "t2", title: "same", artists: [], album: nil, duration: nil, trackNumber: nil),
            Track(id: "t3", title: "Alpha", artists: [ArtistRef(id: nil, name: "Air")], album: AlbumRef(id: "a", name: "Parklife"), duration: 200, trackNumber: 1),
            Track(id: "t4", title: "Same", artists: [ArtistRef(id: nil, name: "Air")], album: AlbumRef(id: "a", name: "Parklife"), duration: 120, trackNumber: 2),
        ]
        var trackPage = Page(sections: [.tracks(TrackSection(title: "", tracks: tracks, mode: .section))])

        // Ties keep original order, missing metadata lands last, album breaks ties by track number
        #expect(trackIDs(trackPage.sorted(ListSort(id: "PL", by: .title, reversed: false))) == ["t3", "t1", "t2", "t4"])
        #expect(trackIDs(trackPage.sorted(ListSort(id: "PL", by: .album, reversed: false))) == ["t3", "t4", "t1", "t2"])
        #expect(trackIDs(trackPage.sorted(ListSort(id: "PL", by: .duration, reversed: false))) == ["t4", "t1", "t3", "t2"])
        #expect(trackIDs(trackPage.sorted(ListSort(id: "PL", by: .duration, reversed: true))) == ["t2", "t3", "t1", "t4"])

        // Cards support ListSort through the same shared helper
        let liked = Card(kind: .playlist, id: BuiltInPlaylist.likedMusic, title: "Liked music")
        let cards = [
            Card(kind: .album, id: "c1", title: "Zeta", subtitle: "Album • Zed"),
            Card(kind: .album, id: "c2", title: "alpha", subtitle: "Album • Air"),
            Card(kind: .album, id: "c3", title: "Beta", subtitle: "Album • Blur"),
        ]
        var cardPage = Page(sections: [.cards(CardSection(title: "", cards: cards, layout: .grid))])
        #expect(cardIDs(cardPage.sorted(ListSort(id: "grid", by: .added, reversed: false))) == ["c1", "c2", "c3"])
        #expect(cardIDs(cardPage.sorted(ListSort(id: "grid", by: .added, reversed: true))) == ["c3", "c2", "c1"])
        #expect(cardIDs(cardPage.sorted(ListSort(id: "grid", by: .title, reversed: false))) == ["c2", "c3", "c1"])
        #expect(cardIDs(cardPage.sorted(ListSort(id: "grid", by: .title, reversed: true))) == ["c1", "c3", "c2"])

        let pinnedCardsPage = Page(sections: [.cards(CardSection(title: "", cards: [liked] + cards, layout: .grid))])
        #expect(cardIDs(pinnedCardsPage.sorted(ListSort(id: "grid", by: .title, reversed: true))) == [BuiltInPlaylist.likedMusic, "c1", "c3", "c2"])

        // Still-loading pages stay untouched for both tracks and cards
        trackPage.more = .tracks(token: "next")
        cardPage.more = .tracks(token: "next")
        #expect(trackIDs(trackPage.sorted(ListSort(id: "PL", by: .title, reversed: false))) == ["t1", "t2", "t3", "t4"])
        #expect(cardIDs(cardPage.sorted(ListSort(id: "grid", by: .title, reversed: false))) == ["c1", "c2", "c3"])
    }

    @Test func letterSupportsListSortAndLibraryAlbum() {
        let tracks = [
            Track(id: "1", title: "Ärger", artists: [ArtistRef(id: nil, name: "Muse")], album: AlbumRef(id: "a1", name: "Origin")),
            Track(id: "2", title: "99 Problems", artists: [ArtistRef(id: nil, name: "Jay")], album: nil),
            Track(id: "3", title: "zebra", artists: [ArtistRef(id: nil, name: "Blur")], album: AlbumRef(id: "a2", name: "Parklife")),
        ]
        var page = Page(sections: [.tracks(TrackSection(title: "", tracks: tracks, mode: .section))])

        // ListSort letters work on non-Library routes for title, artist and album
        #expect(page.letter(at: 0, sorts: [:], listSort: ListSort(id: "PL", by: .title, reversed: false), on: .playlist("PL")) == "A")
        #expect(page.letter(at: 0, sorts: [:], listSort: ListSort(id: "PL", by: .artist, reversed: false), on: .playlist("PL")) == "M")
        #expect(page.letter(at: 0, sorts: [:], listSort: ListSort(id: "PL", by: .album, reversed: false), on: .playlist("PL")) == "O")
        #expect(page.letter(at: 0.5, sorts: [:], listSort: ListSort(id: "PL", by: .album, reversed: false), on: .playlist("PL")) == "#")
        #expect(page.letter(at: 1, sorts: [:], listSort: ListSort(id: "PL", by: .album, reversed: false), on: .playlist("PL")) == "P")
        #expect(page.letter(at: 0, sorts: [:], listSort: ListSort(id: "PL", by: .duration, reversed: false), on: .playlist("PL")) == nil)
        #expect(page.letter(at: 0, sorts: [:], listSort: ListSort(id: "PL", by: .added, reversed: true), on: .playlist("PL")) == nil)

        // Library songs also report jump letters in album order
        #expect(page.letter(at: 0, sorts: [.songs: .album], on: .librarySongs) == "O")
        #expect(page.letter(at: 0.5, sorts: [.songs: .album], on: .librarySongs) == "#")
        #expect(page.letter(at: 0, sorts: [.songs: .duration], on: .librarySongs) == nil)

        // Cards report title letters via listSort and return nil for album
        let cardPage = Page(sections: [.cards(CardSection(title: "", cards: [
            Card(kind: .album, id: "1", title: "Currents", subtitle: "Album • Tame Impala"),
            Card(kind: .album, id: "2", title: "Lonerism", subtitle: "Album • Tame Impala"),
        ], layout: .grid))])
        #expect(cardPage.letter(at: 0, sorts: [:], listSort: ListSort(id: "ar", by: .title, reversed: false), on: .artist("UC1")) == "C")
        #expect(cardPage.letter(at: 0, sorts: [:], listSort: ListSort(id: "ar", by: .album, reversed: false), on: .artist("UC1")) == nil)

        // Incomplete or multi-section pages return nil
        page.more = .tracks(token: "t")
        #expect(page.letter(at: 0, sorts: [:], listSort: ListSort(id: "PL", by: .title, reversed: false), on: .playlist("PL")) == nil)
        let preview = Page(sections: [.tracks(TrackSection(title: "Songs", tracks: tracks, mode: .section, more: .librarySongs))])
        #expect(preview.letter(at: 0, sorts: [.songs: .title], on: .librarySongs) == nil)
    }

    @Test func fastASCIIPathMatchesICUCollation() {
        let tricky = [
            "",
            " ",
            "  ",
            "        ",
            "         ",
            "a",
            "A",
            "a ",
            "a b",
            "ab",
            "AB",
            "abcdefg",
            "abcdefgh",
            "ABCDEFGH",
            "abcdefgh ",
            "abcdefghi",
            "ABCDEFGHI",
            "abcdefghj",
            "The Beatles",
            "The Beach Boys",
            "The Rolling Stones",
            "The Rolling Pin",
            "The Rolling Stones Live",
            "the rolling stones",
            "1",
            "01",
            "001",
            "2",
            "02",
            "002",
            "10",
            "0",
            "00",
            "01a",
            "1b",
            "Track 10",
            "Track 2",
            "track 2",
            "Track 1",
            "Track 01",
            "Track 100",
            "Track a",
            "Track 10A",
            "Track 10b",
            "a1",
            "Beyoncé",
            "BEYONCE",
            "Straße",
            "Strasse",
            "Æther",
            "Aether",
            "øslo",
            "oslo",
            "Ärger",
            "Arger",
            "İstanbul",
            "Istanbul",
        ]
        // Reverse input so the sort exercises both ascending and descending branches thoroughly
        let inputs = tricky + tricky.reversed()
        let tracks = inputs.enumerated().map { Track(id: "v\($0.offset)", title: $0.element) }
        let page = Page(sections: [.tracks(TrackSection(title: "Songs", tracks: tracks, mode: .section))])
        let sorted = page.sorted(ListSort(id: "eq", by: .title, reversed: false))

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
        #expect(trackIDs(sorted) == expected)

        // Also check a purely ASCII set so every single compare stays on the fast path
        let pureASCII = [
            "abcdefghj", "abcdefgh", "abcdefghi", "ABCDEFGH", "abcdefg",
            "The Rolling Stones Live", "The Rolling Stones", "The Rolling Pin",
            "The Beatles", "The Beach Boys", "a b", "ab", "a ", "a", "",
            "Track 10", "Track 2", "Track 1", "Track 02", "Track 01", "Track 002",
            "01", "1", "00", "0", "Track a", "2", "10",
        ]
        let asciiTracks = pureASCII.enumerated().map { Track(id: "a\($0.offset)", title: $0.element) }
        let asciiPage = Page(sections: [.tracks(TrackSection(title: "Songs", tracks: asciiTracks, mode: .section))])
        let asciiSorted = asciiPage.sorted(ListSort(id: "ascii", by: .title, reversed: false))
        let asciiExpected = asciiTracks.enumerated().sorted { a, b in
            let order = a.element.title.compare(
                b.element.title,
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive, .numeric],
                locale: locale
            )
            return order == .orderedSame ? a.offset < b.offset : order == .orderedAscending
        }
        .map(\.element.id)
        #expect(trackIDs(asciiSorted) == asciiExpected)
    }
}
