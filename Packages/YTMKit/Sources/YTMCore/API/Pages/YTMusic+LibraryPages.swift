import Foundation

extension YTMusic {
    private static let librarySongsShown = 10
    private static let librarySignIn: LocalizedStringResource = "Sign in to see your playlists, albums and artists."

    @concurrent
    func libraryPage(_ sorts: [LibraryList: LibrarySort] = [:], includePodcasts: Bool = true) async throws -> Page {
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
        try await following(songs, authenticated: true, whole: true, fieldMask: FieldMasks.libraryArtists, locale: locale) {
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
        fieldMask: String = FieldMasks.libraryShelf, locale: ContentLocale
    ) async throws -> JSON {
        let response = try await innerTube.continuation(list.token(sorts[list, default: .added]), fieldMask: fieldMask, locale: locale)
        return LibraryList.shelf(in: try Self.ofAccount(response, Self.librarySignIn))
    }

    func libraryCards(
        _ shelf: JSON, all: Bool, whole: Bool = false, fieldMask: String? = nil, locale: ContentLocale
    ) async throws -> [Card] {
        let context = ItemContext(language: locale.hl)
        var cards = Renderers.cards(LibraryList.items(shelf), context: context)
        if all {
            try await following(shelf, authenticated: true, whole: whole, fieldMask: fieldMask, locale: locale) {
                cards += Renderers.cards($0, context: context)
            }
        }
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

    /// Each whole list in the order chosen for it, uploaded albums as albums, Library's previews keeping the order
    /// fetched as they hold only the first batch
    public func sorted(_ sorts: [LibraryList: LibrarySort], on route: Route) -> Page {
        // Songs still loading would reshuffle with every batch
        guard more == nil else { return self }
        var page = self
        for (at, section) in sections.enumerated() where section.more == nil {
            guard let list = LibraryList(section, on: route), let sort = sorts[list], sort != .added else { continue }
            switch section {
            case .cards(var shown):
                // Liked music leads, as it does in YouTube's order
                let lead = shown.cards.first?.id == BuiltInPlaylist.likedMusic ? 1 : 0
                shown.cards = Array(shown.cards.prefix(lead))
                    + sort.sorted(shown.cards.dropFirst(lead), title: \.title, artist: \.albumArtist, year: \.year)
                page.sections[at] = .cards(shown)
            case .tracks(var shown):
                shown.tracks = sort.sorted(shown.tracks[...], title: \.title, artist: \.artistNames, year: { _ in nil })
                page.sections[at] = .tracks(shown)
            }
        }
        return page
    }

    /// A playlist's or album's songs, its first section, in the order chosen once whole
    public func sorted(_ sort: ListSort) -> Page {
        guard more == nil, case .tracks(var shown)? = sections.first else { return self }
        if sort.by != .added {
            shown.tracks = sort.by.sorted(
                shown.tracks[...], title: \.title, artist: \.artistNames, year: { _ in nil }, album: { $0.album?.name ?? "" },
                trackNumber: \.trackNumber, length: \.duration
            )
        }
        if sort.reversed { shown.tracks.reverse() }
        var page = self
        page.sections[0] = .tracks(shown)
        return page
    }

    /// The letter reached a fraction of the way down the lone whole list of a page, only in A to Z or artist order
    public func letter(at fraction: Double, sorts: [LibraryList: LibrarySort], on route: Route) -> String? {
        guard fraction.isFinite, more == nil, sections.count == 1, let section = sections.first, section.more == nil,
              let list = LibraryList(section, on: route), let sort = sorts[list], sort == .title || sort == .artist
        else { return nil }
        func reached<Item>(_ items: [Item], title: (Item) -> String, artist: (Item) -> String) -> String? {
            guard !items.isEmpty else { return nil }
            let item = items[min(items.count - 1, max(0, Int(fraction * Double(items.count))))]
            return LibrarySort.initial(of: sort == .artist ? artist(item) : title(item))
        }
        switch section {
        case .cards(let shown): return reached(shown.cards, title: \.title, artist: \.albumArtist)
        case .tracks(let shown): return reached(shown.tracks, title: \.title, artist: \.artistNames)
        }
    }
}

private extension LibrarySort {
    /// The first letter of a key folded as the sort compares it, else a hash for a number, a symbol or none
    static func initial(of key: String) -> String {
        guard let first = key.first, first.isLetter else { return "#" }
        return String(first).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current).uppercased()
    }

    /// Pre-folded ASCII key for fast English sorting, keeping `raw` for exact ICU collation on other locales or non-ASCII
    private struct SortKey {
        let raw: String
        let folded: String
        let isSimpleASCII: Bool

        init(_ raw: String, fastEnglish: Bool) {
            self.raw = raw
            if raw.isEmpty {
                folded = ""
                isSimpleASCII = fastEnglish
                return
            }
            guard fastEnglish else {
                folded = ""
                isSimpleASCII = false
                return
            }
            let utf8 = raw.utf8
            var hasUpper = false
            for byte in utf8 {
                if byte >= 65, byte <= 90 {
                    hasUpper = true
                } else if !((byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) || byte == 0x20) {
                    folded = ""
                    isSimpleASCII = false
                    return
                }
            }
            isSimpleASCII = true
            if hasUpper {
                folded = String(unsafeUninitializedCapacity: utf8.count) { buf in
                    var i = 0
                    for byte in utf8 {
                        buf[i] = byte >= 65 && byte <= 90 ? byte | 0x20 : byte
                        i += 1
                    }
                    return i
                }
            } else {
                folded = raw
            }
        }
    }

    /// English-locale numeric comparison for pre-folded `[a-z0-9 ]` strings, walking `utf8` directly so small strings hit the fast path
    private static func compareSimpleASCII(_ a: String, _ b: String) -> ComparisonResult? {
        let au = a.utf8
        let bu = b.utf8
        var i = au.startIndex
        var j = bu.startIndex
        let endA = au.endIndex
        let endB = bu.endIndex
        while i < endA, j < endB {
            let ca = au[i]
            let cb = bu[j]
            if ca >= 48, ca <= 57, cb >= 48, cb <= 57 {
                var zerosA = 0
                while i < endA, au[i] == 48 {
                    au.formIndex(after: &i)
                    zerosA += 1
                }
                var zerosB = 0
                while j < endB, bu[j] == 48 {
                    bu.formIndex(after: &j)
                    zerosB += 1
                }
                let sigA = i
                var lenA = 0
                while i < endA, au[i] >= 48, au[i] <= 57 {
                    au.formIndex(after: &i)
                    lenA += 1
                }
                let sigB = j
                var lenB = 0
                while j < endB, bu[j] >= 48, bu[j] <= 57 {
                    bu.formIndex(after: &j)
                    lenB += 1
                }
                if lenA != lenB { return lenA < lenB ? .orderedAscending : .orderedDescending }
                var ka = sigA
                var kb = sigB
                while ka < i {
                    let xa = au[ka]
                    let xb = bu[kb]
                    if xa != xb { return xa < xb ? .orderedAscending : .orderedDescending }
                    au.formIndex(after: &ka)
                    bu.formIndex(after: &kb)
                }
                // Different leading-zero counts delegate to ICU to keep tie-breaking exact
                if zerosA != zerosB { return nil }
                continue
            }
            if ca != cb { return ca < cb ? .orderedAscending : .orderedDescending }
            au.formIndex(after: &i)
            bu.formIndex(after: &j)
        }
        if i == endA, j == endB { return .orderedSame }
        return i == endA ? .orderedAscending : .orderedDescending
    }

    /// By title, artist, year, album or length, missing keys last, folded so BEYONCE and Beyoncé tie, ties keep the list's order
    func sorted<Item>(
        _ items: ArraySlice<Item>, title: (Item) -> String, artist: (Item) -> String, year: (Item) -> Int?,
        album: (Item) -> String = { _ in "" }, trackNumber: (Item) -> Int? = { _ in nil }, length: (Item) -> Int? = { _ in nil }
    ) -> [Item] {
        guard items.count > 1 else { return Array(items) }
        func makeLocale() -> (locale: Locale, fastEnglish: Bool) {
            let locale = Locale.current
            let fast = (locale.language.languageCode == .english && locale.collation == .standard) || locale.identifier == "en_US_POSIX"
            return (locale, fast)
        }
        func compare(_ a: SortKey, _ b: SortKey, locale: Locale) -> ComparisonResult {
            if a.isSimpleASCII, b.isSimpleASCII {
                if a.folded == b.folded { return .orderedSame }
                if let fast = Self.compareSimpleASCII(a.folded, b.folded) { return fast }
            } else if a.raw == b.raw {
                return .orderedSame
            }
            return a.raw.compare(b.raw, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive, .numeric], locale: locale)
        }
        switch self {
        case .added:
            return Array(items)
        case .duration:
            var rows = items.enumerated().map { (number: length($0.element) ?? Int.max, at: $0.offset, item: $0.element) }
            rows.sort { $0.number != $1.number ? $0.number < $1.number : $0.at < $1.at }
            return rows.map(\.item)
        case .title:
            let (locale, fastEnglish) = makeLocale()
            var rows = items.enumerated().map { (title: SortKey(title($0.element), fastEnglish: fastEnglish), at: $0.offset, item: $0.element) }
            rows.sort { a, b in
                let titles = compare(a.title, b.title, locale: locale)
                return titles == .orderedSame ? a.at < b.at : titles == .orderedAscending
            }
            return rows.map(\.item)
        case .artist:
            let (locale, fastEnglish) = makeLocale()
            var rows = items.enumerated().map {
                (
                    named: SortKey(artist($0.element), fastEnglish: fastEnglish),
                    title: SortKey(title($0.element), fastEnglish: fastEnglish),
                    at: $0.offset, item: $0.element
                )
            }
            rows.sort { a, b in
                if a.named.raw.isEmpty != b.named.raw.isEmpty { return b.named.raw.isEmpty }
                let order = compare(a.named, b.named, locale: locale)
                if order != .orderedSame { return order == .orderedAscending }
                let titles = compare(a.title, b.title, locale: locale)
                return titles == .orderedSame ? a.at < b.at : titles == .orderedAscending
            }
            return rows.map(\.item)
        case .year:
            let (locale, fastEnglish) = makeLocale()
            var rows = items.enumerated().map {
                (
                    year: year($0.element) ?? Int.min,
                    named: SortKey(artist($0.element), fastEnglish: fastEnglish),
                    title: SortKey(title($0.element), fastEnglish: fastEnglish),
                    at: $0.offset, item: $0.element
                )
            }
            rows.sort { a, b in
                if a.year != b.year { return a.year > b.year }
                if a.named.raw.isEmpty != b.named.raw.isEmpty { return b.named.raw.isEmpty }
                let order = compare(a.named, b.named, locale: locale)
                if order != .orderedSame { return order == .orderedAscending }
                let titles = compare(a.title, b.title, locale: locale)
                return titles == .orderedSame ? a.at < b.at : titles == .orderedAscending
            }
            return rows.map(\.item)
        case .album:
            let (locale, fastEnglish) = makeLocale()
            var rows = items.enumerated().map {
                (named: SortKey(album($0.element), fastEnglish: fastEnglish), number: trackNumber($0.element) ?? Int.max, at: $0.offset, item: $0.element)
            }
            rows.sort { a, b in
                if a.named.raw.isEmpty != b.named.raw.isEmpty { return b.named.raw.isEmpty }
                let order = compare(a.named, b.named, locale: locale)
                if order != .orderedSame { return order == .orderedAscending }
                if a.number != b.number { return a.number < b.number }
                return a.at < b.at
            }
            return rows.map(\.item)
        }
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

extension Card {
    /// From the composed subtitle, "Album • Artist • 2024", what lies between the type, which always leads, and any year.
    // A four-digit artist without a year reads as the year, an artist on Card would tell them apart.
    var albumArtist: String {
        subtitle.split(separator: " • ", omittingEmptySubsequences: false).dropFirst().dropLast(year == nil ? 0 : 1).joined(separator: " • ")
    }
}

/// Keyed by name in the settings
public enum LibraryList: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
    case playlists, albums, artists, songs, podcasts

    public init?(_ route: Route) {
        guard let list = Self.allCases.first(where: { $0.route == route }) else { return nil }
        self = list
    }

    /// The list a section shows, on Library by its title as the podcasts' cards can be playlists
    public init?(_ section: Section, on route: Route) {
        switch route {
        case .library:
            guard let list = Self.allCases.first(where: { $0.title == section.title }) else { return nil }
            self = list
        case .libraryUploadedAlbums:
            self = .albums
        case .libraryPodcasts:
            // Episodes keep their own order, only the shows sort
            guard case .cards = section else { return nil }
            self = .podcasts
        default:
            self.init(route)
        }
    }

    /// Artist and Release year only where the cards or rows name them
    var sorts: [LibrarySort] {
        switch self {
        case .albums: [.added, .title, .artist, .year]
        case .songs: [.added, .title, .artist]
        case .playlists, .artists, .podcasts: [.added, .title]
        }
    }

    /// Those that order a preview cut short too, as the phone sorts whole lists only, and the one chosen
    public func sorts(whole: Bool, chosen: LibrarySort) -> [LibrarySort] {
        sorts.filter { whole || $0 == chosen || $0 == .added || sortedByYouTube($0) }
    }

    /// Whether YouTube sends it in that order, so its preview is too, playlists and podcasts having no known A to Z
    /// params, the rest sorted on the phone, whole lists only
    public func sortedByYouTube(_ sort: LibrarySort) -> Bool {
        sort == .title && self != .playlists && self != .podcasts
    }

    public var route: Route {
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

    /// Opens the list as YouTube Music's library does, recently added first or A to Z where YouTube sorts it
    func token(_ sort: LibrarySort) -> String {
        let alphabetical: Int64 = sortedByYouTube(sort) ? 1 : 0
        // Field 5 holds the order then its direction, newest first or A to Z
        var params = Protobuf.field(48, Protobuf.field(5, Protobuf.field(1, alphabetical) + Protobuf.field(2, 1 - alphabetical)))
        if self != .podcasts { params += Protobuf.field(100, 1) }
        let browse = Protobuf.field(2, Data(browseId.utf8)) + Protobuf.field(3, Data(params.base64EncodedString().utf8))
        return Protobuf.field(80_226_972, browse).base64EncodedString().replacingOccurrences(of: "=", with: "%3D")
    }

    private var browseId: String {
        switch self {
        case .playlists: "FEmusic_liked_playlists"
        case .albums: "FEmusic_liked_albums"
        case .artists: "FEmusic_library_corpus_artists"
        case .songs: "FEmusic_liked_videos"
        case .podcasts: "FEmusic_library_non_music_audio_list"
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

    static func likedMusicCard(_ response: JSON, language: String = InnerTube.english) -> Card? {
        let shelf = Renderers.trackShelf(in: response)
        guard shelf.exists else { return nil }
        let header = Renderers.detailHeader(in: response)
        let count = Renderers.continuation(shelf) == nil
            ? Renderers.tracks(shelf["contents"].array, context: ItemContext(language: language)).count
            : Renderers.trackCount(header)
        let label = String(localized: "Auto playlist")
        return Card(
            kind: .playlist, id: BuiltInPlaylist.likedMusic, title: String(localized: "Liked music"),
            subtitle: count.map { "\(label) • \(Formatting.songs($0))" } ?? label,
            thumbnail: Thumbnail.pick(Thumbnail.list(in: header), edge: Thumbnail.card)
        )
    }
}
