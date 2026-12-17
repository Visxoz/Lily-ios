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

    /// Sorts each whole Library list in its chosen order and direction, leaving previews as fetched
    public func sorted(_ sorts: [LibraryList: LibrarySort], reversed: Set<LibraryList> = [], on route: Route) -> Page {
        // Skip while still loading so rows don't jump around with each batch
        guard more == nil else { return self }
        var page = self
        for (at, section) in sections.enumerated() where section.more == nil {
            guard let list = LibraryList(section, on: route) else { continue }
            let sort = sorts[list, default: .added]
            let isReversed = reversed.contains(list)
            switch section {
            case .cards(var shown):
                shown.cards = sort.sortedCards(shown.cards, reversed: isReversed)
                page.sections[at] = .cards(shown)
            case .tracks(var shown):
                shown.tracks = sort.sortedTracks(shown.tracks, reversed: isReversed)
                page.sections[at] = .tracks(shown)
            }
        }
        return page
    }

    /// Sorts a playlist's, album's or card grid's first section once the whole page is loaded
    public func sorted(_ sort: ListSort) -> Page {
        guard more == nil, let first = sections.first else { return self }
        var page = self
        switch first {
        case .tracks(var shown):
            shown.tracks = sort.by.sortedTracks(shown.tracks, reversed: sort.reversed)
            page.sections[0] = .tracks(shown)
        case .cards(var shown):
            shown.cards = sort.by.sortedCards(shown.cards, reversed: sort.reversed)
            page.sections[0] = .cards(shown)
        }
        return page
    }

    /// Picks the jump letter for a whole alphabetical list, from Library or a list sort
    public func letter(
        at fraction: Double, sorts: [LibraryList: LibrarySort], listSort: ListSort? = nil, on route: Route
    ) -> String? {
        guard fraction.isFinite, more == nil, sections.count == 1, let section = sections.first, section.more == nil else {
            return nil
        }
        let sort = listSort?.by ?? LibraryList(section, on: route).flatMap { sorts[$0] }
        guard let sort, sort == .title || sort == .artist || sort == .album else { return nil }
        func reached<Item>(
            _ items: [Item], title: (Item) -> String, artist: (Item) -> String, album: ((Item) -> String)? = nil
        ) -> String? {
            guard !items.isEmpty else { return nil }
            let item = items[min(items.count - 1, max(0, Int(fraction * Double(items.count))))]
            switch sort {
            case .title: return LibrarySort.initial(of: title(item))
            case .artist: return LibrarySort.initial(of: artist(item))
            case .album: return album.map { LibrarySort.initial(of: $0(item)) }
            default: return nil
            }
        }
        switch section {
        case .cards(let shown): return reached(shown.cards, title: \.title, artist: \.albumArtist)
        case .tracks(let shown): return reached(shown.tracks, title: \.title, artist: \.artistNames, album: { $0.album?.name ?? "" })
        }
    }
}

private extension LibrarySort {
    /// The first letter of a key folded as the sort compares it, else a hash for a number, a symbol or none
    static func initial(of key: String) -> String {
        guard let first = key.first, first.isLetter else { return "#" }
        return String(first).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current).uppercased()
    }

    /// Liked music stays on top even when flipped, as it leads in YouTube's own order
    func sortedCards(_ cards: [Card], reversed: Bool) -> [Card] {
        guard cards.count > 1, self != .added || reversed else { return cards }
        let lead = cards.first?.id == BuiltInPlaylist.likedMusic ? 1 : 0
        let rest = sorted(cards.dropFirst(lead), reversed: reversed, title: \.title, artist: \.albumArtist, year: \.year)
        guard lead > 0 else { return rest }
        var result: [Card] = []
        result.reserveCapacity(cards.count)
        result.append(cards[0])
        result.append(contentsOf: rest)
        return result
    }

    /// Sorts tracks by the chosen key and flips the result when reversed
    func sortedTracks(_ tracks: [Track], reversed: Bool) -> [Track] {
        guard tracks.count > 1, self != .added || reversed else { return tracks }
        return sorted(
            tracks[...], reversed: reversed, title: \.title, artist: \.artistNames, year: { _ in nil },
            album: { $0.album?.name ?? "" }, trackNumber: \.trackNumber, length: \.duration
        )
    }

    /// Packs an 8-byte lowercased ASCII prefix so most English compares stay in a single register
    private struct SortKey {
        // Pack flags into one byte so each sort key stays compact
        static let simpleASCII: UInt8 = 1 << 0
        static let hasDigit: UInt8 = 1 << 1
        static let fitsInPrefix: UInt8 = 1 << 2

        let raw: String
        let prefix: UInt64
        let flags: UInt8

        init(_ raw: String, fastEnglish: Bool) {
            self.raw = raw
            guard fastEnglish else {
                prefix = 0
                flags = 0
                return
            }
            if raw.isEmpty {
                prefix = 0
                flags = Self.simpleASCII | Self.fitsInPrefix
                return
            }
            let scan: (prefix: UInt64, flags: UInt8) = raw.utf8.withContiguousStorageIfAvailable { buf in
                Self.scanASCII(buf)
            } ?? Self.scanASCII(raw.utf8)
            prefix = scan.prefix
            flags = scan.flags
        }

        private static func scanASCII<S: Sequence>(_ bytes: S) -> (UInt64, UInt8) where S.Element == UInt8 {
            var packed: UInt64 = 0
            var count = 0
            var digits = false
            for byte in bytes {
                let lower: UInt8
                if byte >= 65, byte <= 90 {
                    lower = byte | 0x20
                } else if (byte >= 97 && byte <= 122) || byte == 0x20 {
                    lower = byte
                } else if byte >= 48, byte <= 57 {
                    digits = true
                    lower = byte
                } else {
                    return (0, 0)
                }
                if count < 8 {
                    packed |= UInt64(lower) << UInt64((7 - count) * 8)
                }
                count += 1
            }
            var result = Self.simpleASCII
            if digits {
                result |= Self.hasDigit
            } else if count <= 8 {
                result |= Self.fitsInPrefix
            }
            return (digits ? 0 : packed, result)
        }
    }

    /// Folds ASCII uppercase to lowercase on the fly with zero allocations
    private static func foldASCII(_ byte: UInt8) -> UInt8 {
        byte >= 65 && byte <= 90 ? byte | 0x20 : byte
    }

    /// Compares two digit-free ASCII byte runs past their matching 8-byte prefix
    private static func comparePureASCIIBytes<C: Collection>(_ a: C, _ b: C) -> ComparisonResult where C.Element == UInt8 {
        var i = a.index(a.startIndex, offsetBy: 8)
        var j = b.index(b.startIndex, offsetBy: 8)
        let endA = a.endIndex
        let endB = b.endIndex
        while i < endA, j < endB {
            let ca = foldASCII(a[i])
            let cb = foldASCII(b[j])
            if ca != cb { return ca < cb ? .orderedAscending : .orderedDescending }
            a.formIndex(after: &i)
            b.formIndex(after: &j)
        }
        if i == endA, j == endB { return .orderedSame }
        return i == endA ? .orderedAscending : .orderedDescending
    }

    private static func comparePureASCII(_ a: String, _ b: String) -> ComparisonResult {
        if let outer = a.utf8.withContiguousStorageIfAvailable({ ab in
            b.utf8.withContiguousStorageIfAvailable { bb in comparePureASCIIBytes(ab, bb) }
        }), let result = outer {
            return result
        }
        return comparePureASCIIBytes(a.utf8, b.utf8)
    }

    /// Compares two ASCII byte runs with English numeric ordering, bailing to ICU on leading-zero ties
    private static func compareSimpleASCIIBytes<C: Collection>(_ a: C, _ b: C) -> ComparisonResult? where C.Element == UInt8 {
        var i = a.startIndex
        var j = b.startIndex
        let endA = a.endIndex
        let endB = b.endIndex
        while i < endA, j < endB {
            let ca = foldASCII(a[i])
            let cb = foldASCII(b[j])
            if ca >= 48, ca <= 57, cb >= 48, cb <= 57 {
                var zerosA = 0
                while i < endA, a[i] == 48 {
                    a.formIndex(after: &i)
                    zerosA += 1
                }
                var zerosB = 0
                while j < endB, b[j] == 48 {
                    b.formIndex(after: &j)
                    zerosB += 1
                }
                let sigA = i
                var lenA = 0
                while i < endA, a[i] >= 48, a[i] <= 57 {
                    a.formIndex(after: &i)
                    lenA += 1
                }
                let sigB = j
                var lenB = 0
                while j < endB, b[j] >= 48, b[j] <= 57 {
                    b.formIndex(after: &j)
                    lenB += 1
                }
                if lenA != lenB { return lenA < lenB ? .orderedAscending : .orderedDescending }
                var ka = sigA
                var kb = sigB
                while ka < i {
                    let xa = a[ka]
                    let xb = b[kb]
                    if xa != xb { return xa < xb ? .orderedAscending : .orderedDescending }
                    a.formIndex(after: &ka)
                    b.formIndex(after: &kb)
                }
                // Different leading-zero counts fall back to ICU so tie-breaking stays exact
                if zerosA != zerosB { return nil }
                continue
            }
            if ca != cb { return ca < cb ? .orderedAscending : .orderedDescending }
            a.formIndex(after: &i)
            b.formIndex(after: &j)
        }
        if i == endA, j == endB { return .orderedSame }
        return i == endA ? .orderedAscending : .orderedDescending
    }

    private static func compareSimpleASCII(_ a: String, _ b: String) -> ComparisonResult? {
        if let outer = a.utf8.withContiguousStorageIfAvailable({ ab in
            b.utf8.withContiguousStorageIfAvailable { bb in compareSimpleASCIIBytes(ab, bb) }
        }), let result = outer {
            return result
        }
        return compareSimpleASCIIBytes(a.utf8, b.utf8)
    }

    private static func compare(_ a: SortKey, _ b: SortKey, locale: Locale) -> ComparisonResult {
        let both = a.flags & b.flags
        if (both & SortKey.simpleASCII) != 0 {
            if ((a.flags | b.flags) & SortKey.hasDigit) == 0 {
                if a.prefix != b.prefix {
                    return a.prefix < b.prefix ? .orderedAscending : .orderedDescending
                }
                let aFits = (a.flags & SortKey.fitsInPrefix) != 0
                let bFits = (b.flags & SortKey.fitsInPrefix) != 0
                if aFits || bFits {
                    if aFits == bFits { return .orderedSame }
                    return aFits ? .orderedAscending : .orderedDescending
                }
                return comparePureASCII(a.raw, b.raw)
            }
            if let fast = compareSimpleASCII(a.raw, b.raw) { return fast }
        } else if a.raw == b.raw {
            return .orderedSame
        }
        return a.raw.compare(b.raw, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive, .numeric], locale: locale)
    }

    /// Missing keys go last and BEYONCE ties Beyoncé, sorting indices so whole items never get shuffled
    func sorted<Item>(
        _ items: ArraySlice<Item>, reversed: Bool, title: (Item) -> String, artist: (Item) -> String,
        year: (Item) -> Int?, album: (Item) -> String = { _ in "" }, trackNumber: (Item) -> Int? = { _ in nil },
        length: (Item) -> Int? = { _ in nil }
    ) -> [Item] {
        guard items.count > 1 else { return Array(items) }
        let count = items.count
        let start = items.startIndex
        func makeLocale() -> (locale: Locale, fastEnglish: Bool) {
            let locale = Locale.current
            let fast = (locale.language.languageCode == .english && locale.collation == .standard) || locale.identifier == "en_US_POSIX"
            return (locale, fast)
        }
        func materialise<Row>(_ rows: ContiguousArray<Row>, index: (Row) -> Int) -> [Item] {
            var out: [Item] = []
            out.reserveCapacity(count)
            if reversed {
                var i = rows.count - 1
                while i >= 0 {
                    out.append(items[index(rows[i])])
                    i -= 1
                }
            } else {
                for row in rows { out.append(items[index(row)]) }
            }
            return out
        }
        switch self {
        case .added:
            return reversed ? Array(items.reversed()) : Array(items)
        case .duration:
            var rows = ContiguousArray<(number: Int, at: Int)>()
            rows.reserveCapacity(count)
            for idx in start..<items.endIndex {
                rows.append((length(items[idx]) ?? Int.max, idx))
            }
            rows.sort { $0.number != $1.number ? $0.number < $1.number : $0.at < $1.at }
            return materialise(rows, index: \.at)
        case .title:
            let (locale, fastEnglish) = makeLocale()
            var rows = ContiguousArray<(title: SortKey, at: Int)>()
            rows.reserveCapacity(count)
            for idx in start..<items.endIndex {
                rows.append((SortKey(title(items[idx]), fastEnglish: fastEnglish), idx))
            }
            rows.sort { a, b in
                let titles = Self.compare(a.title, b.title, locale: locale)
                return titles == .orderedSame ? a.at < b.at : titles == .orderedAscending
            }
            return materialise(rows, index: \.at)
        case .artist:
            let (locale, fastEnglish) = makeLocale()
            var rows = ContiguousArray<(named: SortKey, title: SortKey, at: Int)>()
            rows.reserveCapacity(count)
            for idx in start..<items.endIndex {
                let item = items[idx]
                rows.append((
                    SortKey(artist(item), fastEnglish: fastEnglish),
                    SortKey(title(item), fastEnglish: fastEnglish),
                    idx
                ))
            }
            rows.sort { a, b in
                if a.named.raw.isEmpty != b.named.raw.isEmpty { return b.named.raw.isEmpty }
                let order = Self.compare(a.named, b.named, locale: locale)
                if order != .orderedSame { return order == .orderedAscending }
                let titles = Self.compare(a.title, b.title, locale: locale)
                return titles == .orderedSame ? a.at < b.at : titles == .orderedAscending
            }
            return materialise(rows, index: \.at)
        case .year:
            let (locale, fastEnglish) = makeLocale()
            var rows = ContiguousArray<(year: Int, named: SortKey, title: SortKey, at: Int)>()
            rows.reserveCapacity(count)
            for idx in start..<items.endIndex {
                let item = items[idx]
                rows.append((
                    year(item) ?? Int.min,
                    SortKey(artist(item), fastEnglish: fastEnglish),
                    SortKey(title(item), fastEnglish: fastEnglish),
                    idx
                ))
            }
            rows.sort { a, b in
                if a.year != b.year { return a.year > b.year }
                if a.named.raw.isEmpty != b.named.raw.isEmpty { return b.named.raw.isEmpty }
                let order = Self.compare(a.named, b.named, locale: locale)
                if order != .orderedSame { return order == .orderedAscending }
                let titles = Self.compare(a.title, b.title, locale: locale)
                return titles == .orderedSame ? a.at < b.at : titles == .orderedAscending
            }
            return materialise(rows, index: \.at)
        case .album:
            let (locale, fastEnglish) = makeLocale()
            var rows = ContiguousArray<(named: SortKey, number: Int, at: Int)>()
            rows.reserveCapacity(count)
            for idx in start..<items.endIndex {
                let item = items[idx]
                rows.append((
                    SortKey(album(item), fastEnglish: fastEnglish),
                    trackNumber(item) ?? Int.max,
                    idx
                ))
            }
            rows.sort { a, b in
                if a.named.raw.isEmpty != b.named.raw.isEmpty { return b.named.raw.isEmpty }
                let order = Self.compare(a.named, b.named, locale: locale)
                if order != .orderedSame { return order == .orderedAscending }
                if a.number != b.number { return a.number < b.number }
                return a.at < b.at
            }
            return materialise(rows, index: \.at)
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

    /// Artist, year, album and length only where the cards or rows name them
    var sorts: [LibrarySort] {
        switch self {
        case .albums: [.added, .title, .artist, .year]
        case .songs: [.added, .title, .artist, .album, .duration]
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
