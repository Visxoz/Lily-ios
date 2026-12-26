import Foundation

extension YTMusic {
    private static let librarySongsShown = 10
    private static let librarySignIn: LocalizedStringResource = "Sign in to see your playlists, albums and artists."

    @concurrent
    func libraryPage(_ sorts: [LibraryList: LibrarySort], includePodcasts: Bool) async throws -> Page {
        try await requireSignIn(Self.librarySignIn)
        let locale = innerTube.currentLocale()
        let context = ItemContext(language: locale.hl)
        async let albums = try? libraryShelf(.albums, sorts, locale: locale)
        async let artists = try? libraryShelf(.artists, sorts, locale: locale)
        async let songs = try? libraryShelf(.songs, sorts, locale: locale)
        async let podcasts = try? (includePodcasts ? libraryShelf(.podcasts, sorts, locale: locale) : nil)
        let playlists = try await libraryPlaylists(all: false, locale: locale)
        let (albumShelf, artistShelf, songShelf) = await (albums ?? .missing, artists ?? .missing, songs ?? .missing)
        let podcastShelf = await podcasts ?? .missing
        try Task.checkCancellation()
        let liked = Renderers.tracks(LibraryList.items(songShelf), context: context)
        let moreSongs = liked.count > Self.librarySongsShown || Renderers.continuation(songShelf) != nil
        let sections: [Section?] = [
            .cards(LibraryList.playlists.title, playlists.cards, layout: .grid, more: playlists.hasMore ? .libraryPlaylists : nil),
            Self.librarySection(.albums, albumShelf, context: context),
            Self.librarySection(.artists, artistShelf, context: context),
            Self.librarySection(.podcasts, podcastShelf, context: context),
            .tracks(LibraryList.songs.title, Array(liked.prefix(Self.librarySongsShown)), mode: .section, more: moreSongs ? .librarySongs : nil),
        ]
        return Page(sections: sections.compactMap(\.self))
    }

    @concurrent
    func libraryListPage(_ route: Route, _ sorts: [LibraryList: LibrarySort]) async throws -> Page {
        guard let list = LibraryList(route) else { throw YTMError(.notFound, String(localized: "This page doesn't exist.")) }
        try await requireSignIn(Self.librarySignIn)
        let locale = innerTube.currentLocale()
        let header = PageHeader(label: String(localized: "Library"), title: list.title)
        let cards: [Card]
        switch list {
        case .songs:
            let shelf = try await libraryShelf(list, sorts, locale: locale)
            return Self.songsPage(header, shelf, language: locale.hl)
        case .playlists:
            cards = try await libraryPlaylists(all: true, locale: locale).cards
        case .podcasts:
            return try await podcastsPage(header, sorts, locale: locale)
        case .albums, .artists:
            cards = try await libraryCards(try await libraryShelf(list, sorts, locale: locale), all: true, locale: locale)
        }
        return Self.cardsPage(header, cards)
    }

    public static func cardsPage(_ header: PageHeader?, _ cards: [Card]) -> Page {
        Page(header: header, sections: [Section.cards("", cards, layout: .grid)].compactMap(\.self))
    }

    /// Library as last loaded for the account the caller keeps it to, `fetchedAt` keeping an edited copy's age
    public func saveLibrary(_ page: Page, fetchedAt: Date? = nil) {
        store.save(page, to: .library, modifiedAt: fetchedAt)
    }

    @concurrent
    public func savedLibrary() async -> Page? {
        store.load(Page.self, from: .library)
    }

    @concurrent
    public func libraryArtists(keeping last: LibraryArtists?) async throws -> LibraryArtists {
        try await requireSignIn(Self.librarySignIn)
        let locale = innerTube.currentLocale()
        let context = ItemContext(language: locale.hl)
        async let artists = libraryCards(
            libraryShelf(.artists, [:], fieldMask: FieldMasks.libraryArtists, locale: locale),
            all: true, whole: true, fieldMask: FieldMasks.libraryArtists, locale: locale
        )
        if let last { return LibraryArtists(try await artists, last.credited) }
        let songs = try await libraryShelf(.songs, [:], fieldMask: FieldMasks.libraryArtists, locale: locale)
        var credited = Set(Renderers.tracks(LibraryList.items(songs), context: context).flatMap(\.artists))
        try await following(
            token: Renderers.continuation(songs), authenticated: true, whole: true, fieldMask: FieldMasks.libraryArtists, locale: locale
        ) {
            credited.formUnion(Renderers.tracks($0, context: context).flatMap(\.artists))
        }
        return LibraryArtists(try await artists, credited)
    }

    /// Saved in an order no longer chosen, it would show one order at the next start then another
    public func forgetSavedLibrary() {
        store.remove(.library)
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

    static func songsPage(_ header: PageHeader, _ shelf: JSON, language: String = InnerTube.english) -> Page {
        var seen = Set<String>()
        let (tracks, fetched) = Renderers.playlistRows(LibraryList.items(shelf), language: language, seen: &seen)
        guard let section = Section.tracks("", tracks, mode: .section) else { return Page(header: header, sections: []) }
        return Page(header: header, sections: [section], more: Renderers.continuation(shelf).map { .tracks(token: $0, seen: seen, fetched: fetched) })
    }

    private static func librarySection(_ list: LibraryList, _ shelf: JSON, context: ItemContext) -> Section? {
        let more = Renderers.continuation(shelf) == nil ? nil : list.route
        return .cards(list.title, Renderers.cards(LibraryList.items(shelf), context: context), layout: .grid, more: more)
    }

    private func libraryPlaylists(all: Bool, locale: ContentLocale) async throws -> (cards: [Card], hasMore: Bool) {
        async let liked = all ? likedMusic(locale: locale) : nil
        let shelf = try await libraryShelf(.playlists, [:], locale: locale)
        let saved = try await libraryCards(shelf, all: all, locale: locale)
        let likedCard = await liked
        try Task.checkCancellation()
        let keepsListed = all && likedCard == nil
        let playlists = saved.filter { keepsListed || $0.id != BuiltInPlaylist.likedMusic }
        return ((likedCard.map { [$0] } ?? []) + playlists, !all && Renderers.continuation(shelf) != nil)
    }

    private func likedMusic(locale: ContentLocale) async -> Card? {
        guard let response = try? await innerTube.browse(
            "VL" + BuiltInPlaylist.likedMusic, fieldMask: FieldMasks.likedMusicCard, locale: locale
        ) else { return nil }
        return LibraryList.likedMusicCard(response, language: locale.hl)
    }

    func libraryShelf(
        _ list: LibraryList, _ sorts: [LibraryList: LibrarySort],
        fieldMask: String? = nil, locale: ContentLocale
    ) async throws -> JSON {
        let mask = fieldMask ?? FieldMasks.libraryShelf(list)
        let response = try await innerTube.continuation(list.token(sorts[list, default: .added]), fieldMask: mask, locale: locale)
        return LibraryList.shelf(in: try Self.ofAccount(response, Self.librarySignIn))
    }

    func libraryCards(
        _ shelf: JSON, all: Bool, whole: Bool = false, fieldMask: String? = nil, locale: ContentLocale
    ) async throws -> [Card] {
        let context = ItemContext(language: locale.hl)
        var cards = Renderers.cards(LibraryList.items(shelf), context: context)
        if all {
            try await following(
                token: Renderers.continuation(shelf), authenticated: true, whole: whole,
                fieldMask: fieldMask ?? FieldMasks.libraryCardsContinuation, locale: locale
            ) {
                cards += Renderers.cards($0, context: context)
            }
        }
        return cards
    }
}
