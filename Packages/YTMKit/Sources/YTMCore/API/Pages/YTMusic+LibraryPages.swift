import Foundation

extension YTMusic {
    private static let librarySongsShown = 10
    private static let librarySignIn: LocalizedStringResource = "Sign in to see your playlists, albums and artists."

    @concurrent
    func libraryPage() async throws -> Page {
        try await requireSignIn(Self.librarySignIn)
        async let albums = try? libraryShelf(.albums)
        async let artists = try? libraryShelf(.artists)
        async let songs = try? libraryShelf(.songs)
        async let podcasts = try? libraryShelf(.podcasts)
        let playlists = try await libraryPlaylists(all: false)
        let (albumShelf, artistShelf, songShelf) = await (albums ?? .missing, artists ?? .missing, songs ?? .missing)
        let podcastShelf = await podcasts ?? .missing
        let liked = Renderers.tracks(LibraryList.items(songShelf))
        let moreSongs = liked.count > Self.librarySongsShown || Renderers.continuation(songShelf) != nil
        let sections: [Section?] = [
            .cards(LibraryList.playlists.title, playlists.cards, layout: .grid, more: playlists.hasMore ? .libraryPlaylists : nil),
            Self.librarySection(.albums, albumShelf),
            Self.librarySection(.artists, artistShelf),
            Self.librarySection(.podcasts, podcastShelf),
            .tracks(LibraryList.songs.title, Array(liked.prefix(Self.librarySongsShown)), mode: .section, more: moreSongs ? .librarySongs : nil),
        ]
        return Page(sections: sections.compactMap(\.self))
    }

    /// The list in full, but for the liked songs, whose rest `more` fetches.
    @concurrent
    func libraryListPage(_ route: Route) async throws -> Page {
        guard let list = LibraryList(route) else { throw YTMError(.notFound, String(localized: "This page doesn't exist.")) }
        try await requireSignIn(Self.librarySignIn)
        let header = PageHeader(label: String(localized: "Library"), title: list.title)
        let cards: [Card]
        switch list {
        case .songs:
            let shelf = try await libraryShelf(list)
            return Self.songsPage(header, shelf)
        case .playlists:
            cards = try await libraryPlaylists(all: true).cards
        case .albums, .artists, .podcasts:
            cards = try await libraryCards(try await libraryShelf(list), all: true)
        }
        return Self.cardsPage(header, cards)
    }

    public static func cardsPage(_ header: PageHeader, _ cards: [Card]) -> Page {
        Page(header: header, sections: [Section.cards("", cards, layout: .grid)].compactMap(\.self))
    }

    /// Library as it last loaded, shown at once on the next start; the caller keeps it to the account it is for.
    public func saveLibrary(_ page: Page) {
        store.save(page, to: .library)
    }

    @concurrent
    public func savedLibrary() async -> Page? {
        store.load(Page.self, from: .library)
    }

    func requireSignIn(_ message: LocalizedStringResource) async throws {
        guard await auth.isSignedIn else { throw YTMError(.notSignedIn, String(localized: message)) }
    }

    /// `response`, unless answered signed out, so it neither read nor changed the account
    static func ofAccount(_ response: JSON, _ message: LocalizedStringResource) throws -> JSON {
        guard !Renderers.answeredSignedOut(response) else { throw YTMError(.notSignedIn, String(localized: message)) }
        return response
    }

    /// `request`'s answer, asked only signed in and refused when answered signed out
    func accountRequest(_ message: LocalizedStringResource, _ request: () async throws -> JSON) async throws -> JSON {
        try await requireSignIn(message)
        return try Self.ofAccount(try await request(), message)
    }

    /// The shelf's first batch, `more` fetches the rest
    static func songsPage(_ header: PageHeader, _ shelf: JSON) -> Page {
        var seen = Set<String>()
        let (tracks, fetched) = Renderers.playlistRows(LibraryList.items(shelf), seen: &seen)
        guard let section = Section.tracks("", tracks, mode: .section) else { return Page(header: header, sections: []) }
        return Page(header: header, sections: [section], more: Renderers.continuation(shelf).map { .tracks(token: $0, seen: seen, fetched: fetched) })
    }

    private static func librarySection(_ list: LibraryList, _ shelf: JSON) -> Section? {
        let more = Renderers.continuation(shelf) == nil ? nil : list.route
        return .cards(list.title, Renderers.cards(LibraryList.items(shelf)), layout: .grid, more: more)
    }

    /// Liked music, then the saved playlists.
    private func libraryPlaylists(all: Bool) async throws -> (cards: [Card], hasMore: Bool) {
        async let liked = likedMusic()
        let shelf = try await libraryShelf(.playlists)
        let saved = try await libraryCards(shelf, all: all)
        let likedCard = await liked
        // Liked music already leads
        let playlists = saved.filter { likedCard == nil || $0.id != BuiltInPlaylist.likedMusic }
        return ((likedCard.map { [$0] } ?? []) + playlists, !all && Renderers.continuation(shelf) != nil)
    }

    private func likedMusic() async -> Card? {
        guard let response = try? await innerTube.browse("VL" + BuiltInPlaylist.likedMusic) else { return nil }
        return LibraryList.likedMusicCard(response)
    }

    private func libraryShelf(_ list: LibraryList) async throws -> JSON {
        LibraryList.shelf(in: try Self.ofAccount(try await innerTube.continuation(list.token), Self.librarySignIn))
    }

    func libraryCards(_ shelf: JSON, all: Bool) async throws -> [Card] {
        var cards = Renderers.cards(LibraryList.items(shelf))
        if all { try await following(shelf, authenticated: true) { cards += Renderers.cards($0) } }
        return cards
    }
}

extension Page {
    /// Library's Pinned row in pin order, with Library's own card where it lists one; older untitled pins show only
    /// where Library lists them.
    public func pinnedSection(_ pins: [Card]) -> Section? {
        guard !pins.isEmpty else { return nil }
        return Section.cards(String(localized: "Pinned"), listed(pins), layout: .carousel)
    }

    /// Every section's cards
    public var cards: [Card] {
        var cards: [Card] = []
        for case .cards(let section) in sections { cards += section.cards }
        return cards
    }

    /// The page's own card for each of `cards`, else the card kept, an untitled one only where listed
    public func listed(_ kept: [Card]) -> [Card] {
        guard !kept.isEmpty else { return [] }
        // Keyed by the few kept, so the page's cards are scanned once uncopied, the first listed winning
        var own = Dictionary(kept.map { (CardKey($0), Card?.none) }, uniquingKeysWith: { first, _ in first })
        var left = own.count
        scan: for case .cards(let section) in sections {
            for card in section.cards {
                let key = CardKey(card)
                guard let slot = own[key], slot == nil else { continue }
                own[key] = card
                left -= 1
                if left == 0 { break scan }
            }
        }
        return kept.compactMap { card in (own[CardKey(card)] ?? nil) ?? (card.title.isEmpty ? nil : card) }
    }

    /// Without the playlists `filed` in folders, a section they empty kept only while it links to more
    public func leavingOut(filed: Set<String>) -> Page {
        guard !filed.isEmpty else { return self }
        var page = self
        page.sections = sections.compactMap { section in
            guard case .cards(var list) = section else { return section }
            list.cards.removeAll { $0.kind == .playlist && filed.contains($0.id) }
            return list.cards.isEmpty && list.more == nil ? nil : .cards(list)
        }
        return page
    }

    /// Each whole list of albums by artist, then title, with those by no one named last. Library's preview, which
    /// links to the rest, keeps YouTube's order.
    public func albumsByArtist() -> Page {
        var page = self
        let locale = Locale.current
        // Whatever the case, accents or width, numbers by value, so BEYONCE and Beyoncé tie and fall to the title
        func compare(_ a: String, _ b: String) -> ComparisonResult {
            a.compare(b, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive, .numeric], locale: locale)
        }
        for (at, section) in sections.enumerated() {
            guard case .cards(var list) = section, list.more == nil, list.cards.contains(where: { $0.kind == .album }) else { continue }
            list.cards = list.cards.map { (artist: $0.albumArtist, card: $0) }
                .sorted { a, b in
                    if a.artist.isEmpty != b.artist.isEmpty { return b.artist.isEmpty }
                    let order = compare(a.artist, b.artist)
                    return order == .orderedSame
                        ? compare(a.card.title, b.card.title) == .orderedAscending
                        : order == .orderedAscending
                }
                .map(\.card)
            page.sections[at] = .cards(list)
        }
        return page
    }
}

/// What `Card.matches` compares
private struct CardKey: Hashable {
    let kind: CardKind
    let id: String

    init(_ card: Card) {
        (kind, id) = (card.kind, card.id)
    }
}

private extension Card {
    /// From the composed subtitle, "Album • Artist • 2024": what lies between the type, which always leads, and any year.
    // shortcut: a four-digit artist without a year reads as the year; an artist on Card would tell them apart.
    var albumArtist: String {
        subtitle.components(separatedBy: " • ").dropFirst().dropLast(year == nil ? 0 : 1).joined(separator: " • ")
    }
}

enum LibraryList: CaseIterable {
    case playlists, albums, artists, songs, podcasts

    init?(_ route: Route) {
        guard let list = Self.allCases.first(where: { $0.route == route }) else { return nil }
        self = list
    }

    var route: Route {
        switch self {
        case .playlists: .libraryPlaylists
        case .albums: .libraryAlbums
        case .artists: .libraryArtists
        case .songs: .librarySongs
        case .podcasts: .libraryPodcasts
        }
    }

    var title: String {
        switch self {
        case .playlists: String(localized: "Playlists")
        case .albums: String(localized: "Albums")
        case .artists: String(localized: "Artists")
        case .songs: String(localized: "Songs")
        case .podcasts: String(localized: "Podcasts")
        }
    }

    /// Opens the list sorted as YouTube Music's library sorts it.
    var token: String {
        switch self {
        case .playlists: "4qmFsgIrEhdGRW11c2ljX2xpa2VkX3BsYXlsaXN0cxoQZ2dNR0tnUUlBQkFCb0FZQg%3D%3D"
        case .albums: "4qmFsgIoEhRGRW11c2ljX2xpa2VkX2FsYnVtcxoQZ2dNR0tnUUlBQkFCb0FZQg%3D%3D"
        case .artists: "4qmFsgIyEh5GRW11c2ljX2xpYnJhcnlfY29ycHVzX2FydGlzdHMaEGdnTUdLZ1FJQUJBQm9BWUI%3D"
        case .songs: "4qmFsgIoEhRGRW11c2ljX2xpa2VkX3ZpZGVvcxoQZ2dNR0tnUUlBQkFCb0FZQg%3D%3D"
        // `FEmusic_library_non_music_audio_list`, recently added first
        case .podcasts: "4qmFsgI0EiRGRW11c2ljX2xpYnJhcnlfbm9uX211c2ljX2F1ZGlvX2xpc3QaDGdnTUdLZ1FJQUJBQg%3D%3D"
        }
    }

    /// The first batch comes in a section list, or as the grid or shelf's own continuation.
    static func shelf(in response: JSON) -> JSON {
        let list = Renderers.sectionList(in: response)
        guard list.exists else { return response["continuationContents"].onlyValue?.value ?? .missing }
        return list["contents"].array.lazy.compactMap(\.onlyValue)
            .first { $0.key == "gridRenderer" || $0.key == "musicShelfRenderer" }?.value ?? .missing
    }

    static func items(_ shelf: JSON) -> [JSON] {
        shelf.first("items", "contents").array
    }

    /// Counts the songs listed when they all are, else the header's count. Nil when the page has no list of songs.
    static func likedMusicCard(_ response: JSON) -> Card? {
        let shelf = Renderers.trackShelf(in: response)
        guard shelf.exists else { return nil }
        let header = Renderers.detailHeader(in: response)
        let count = Renderers.continuation(shelf) == nil ? Renderers.tracks(shelf["contents"].array).count : Renderers.trackCount(header)
        let label = String(localized: "Auto playlist")
        return Card(
            kind: .playlist, id: BuiltInPlaylist.likedMusic, title: String(localized: "Liked music"),
            subtitle: count.map { "\(label) • \(Formatting.songs($0))" } ?? label,
            thumbnail: Thumbnail.pick(Thumbnail.list(in: header), edge: Thumbnail.card)
        )
    }
}
