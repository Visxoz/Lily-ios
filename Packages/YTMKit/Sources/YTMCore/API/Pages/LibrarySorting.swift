import Foundation

extension Page {
    /// Library's Pinned row in pin order, with Library's own card where it lists one; older untitled pins show only
    /// where Library lists them.
    public func pinnedSection(_ pins: [Card]) -> Section? {
        guard !pins.isEmpty else { return nil }
        return Section.cards(String(localized: "Pinned"), listed(pins), layout: .carousel)
    }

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

    /// Compares two digit-free ASCII byte runs past their matching 8-byte prefix
    private static func comparePureASCIIBytes<C: Collection>(_ a: C, _ b: C) -> ComparisonResult where C.Element == UInt8 {
        var i = a.index(a.startIndex, offsetBy: 8)
        var j = b.index(b.startIndex, offsetBy: 8)
        let endA = a.endIndex
        let endB = b.endIndex
        while i < endA, j < endB {
            let ca = a[i].asciiLowercased
            let cb = b[j].asciiLowercased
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
            let ca = a[i].asciiLowercased
            let cb = b[j].asciiLowercased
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
                for row in rows.reversed() { out.append(items[index(row)]) }
            } else {
                for row in rows { out.append(items[index(row)]) }
            }
            return out
        }
        switch self {
        case .added:
            // Unreversed never gets here, both callers hand the list back as it is
            return items.reversed()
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
        case .artist, .year:
            let (locale, fastEnglish) = makeLocale()
            var rows = ContiguousArray<(year: Int, named: SortKey, title: SortKey, at: Int)>()
            rows.reserveCapacity(count)
            for idx in start..<items.endIndex {
                let item = items[idx]
                rows.append((
                    self == .year ? year(item) ?? Int.min : 0,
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
