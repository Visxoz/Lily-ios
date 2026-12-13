import Foundation

extension YTMusic {
    /// Each kind from its own filtered search, all at once. Only the songs must arrive; any other kind that fails is
    /// left out, unretried, as the page waits for every kind and a retry waits seconds.
    func searchPage(_ query: String) async throws -> Page {
        async let top = try? topResult(query)
        async let songs = searchShelf(query, .songs, cacheChip: true)
        // Uploads too: slowed and sped-up edits, mashups and live versions are videos, not songs, on YouTube Music.
        async let videos = try? searchShelf(query, .videos, retries: 0, cacheChip: true)
        async let artists = try? searchShelf(query, .artists, retries: 0, cacheChip: true)
        async let albums = try? searchShelf(query, .albums, retries: 0, cacheChip: true)
        async let playlists = try? searchShelf(query, .playlists, retries: 0, cacheChip: true)
        let sections = try await [top, songs, videos, artists, albums, playlists].compactMap(\.self)
        guard !sections.isEmpty else { throw YTMError(.notFound, Self.noResults(query)) }
        return Page(sections: sections)
    }

    func search(_ query: String, _ kind: SearchKind, retries: Int = InnerTube.retries) async throws -> Section? {
        try await searchShelf(query, kind, retries: retries, cacheChip: false)
    }

    private func searchShelf(
        _ query: String, _ kind: SearchKind, retries: Int = InnerTube.retries, cacheChip: Bool
    ) async throws -> Section? {
        try await shelf(query, kind, layout: .carousel, retries: retries, cacheChip: cacheChip)?.section.retitled(kind.title)
    }

    /// One kind in full: reuses a fresh chip cached by "All" when available, else fetches the first batch now
    func searchPage(_ query: String, _ kind: SearchKind) async throws -> Page {
        let locale = innerTube.currentLocale()
        // The account's own matches change with its library, so only the app's page cache keeps them
        if kind.scoped {
            let response = try await accountRequest("Sign in to see your library and history.") {
                try await innerTube.post(
                    "search", body: ["query": query, "params": kind.params], authenticated: true,
                    fieldMask: FieldMasks.searchFiltered(authenticated: true), locale: locale
                )
            }
            return try Self.scopedPage(response, query: query, language: locale.hl)
        }
        if let cached = apiCache.searchShelf(query: query, kind: kind, locale: locale) {
            return cached
        }
        guard let (section, shelf) = try await shelf(
            query, kind, layout: .grid, retries: InnerTube.retries, locale: locale, cacheChip: true
        ) else {
            let message = switch kind {
            case .songs: String(localized: "No songs for \u{201C}\(query)\u{201D}")
            case .videos: String(localized: "No videos for \u{201C}\(query)\u{201D}")
            case .artists: String(localized: "No artists for \u{201C}\(query)\u{201D}")
            case .albums: String(localized: "No albums for \u{201C}\(query)\u{201D}")
            case .playlists: String(localized: "No playlists for \u{201C}\(query)\u{201D}")
            case .podcasts: String(localized: "No podcasts for \u{201C}\(query)\u{201D}")
            case .episodes: String(localized: "No episodes for \u{201C}\(query)\u{201D}")
            case .library, .uploads: Self.noResults(query)
            }
            throw YTMError(.notFound, message)
        }
        return Self.chipPage(for: section, shelf: shelf)
    }

    private static func noResults(_ query: String) -> String {
        String(localized: "No results for \u{201C}\(query)\u{201D}")
    }

    /// A shelf per section and only the first page, as YouTube's few shelves here rarely go on
    static func scopedPage(_ response: JSON, query: String, language: String) throws -> Page {
        let sections = Renderers.sections(
            Renderers.sectionList(in: response), context: ItemContext(language: language), mode: .radio, layout: .carousel
        )
        guard !sections.isEmpty else { throw YTMError(.notFound, noResults(query)) }
        return Page(sections: sections)
    }

    static func chipPage(for section: Section, shelf: JSON) -> Page {
        let more = Renderers.continuation(shelf).map { Continuation.search(token: $0, stepsLeft: Self.searchSteps) }
        return Page(sections: [section.asSearchChip], more: more)
    }

    static func addingSearchBatch(
        _ batch: (items: [JSON], token: String?)?, to page: Page, stepsLeft: Int, language: String = InnerTube.english
    ) -> (page: Page, whole: Bool) {
        guard let batch else { return (page, false) }
        var page = page
        page.more = nil
        // A batch of only repeats ends it, else a looping continuation pages forever
        let added = page.sections[0].append(batch.items, context: ItemContext(language: language), unique: true)
        if let next = batch.token, added, stepsLeft > 1 {
            page.more = .search(token: next, stepsLeft: stepsLeft - 1)
        }
        return (page, true)
    }

    /// YouTube ends a kind's list itself, at around 30 steps for a popular artist's songs; this only stops one that
    /// never ends.
    private static let searchSteps = 50

    private func shelf(
        _ query: String, _ kind: SearchKind, layout: CardLayout, retries: Int,
        locale: ContentLocale? = nil, cacheChip: Bool = false
    ) async throws -> (section: Section, shelf: JSON)? {
        let locale = locale ?? innerTube.currentLocale()
        let response = try await innerTube.post(
            "search", body: ["query": query, "params": kind.params], authenticated: false,
            retries: retries, fieldMask: FieldMasks.searchFiltered(authenticated: false), locale: locale
        )
        return parseSearchShelf(response, query: query, kind: kind, layout: layout, locale: locale, cacheChip: cacheChip)
    }

    func parseSearchShelf(
        _ response: JSON, query: String, kind: SearchKind, layout: CardLayout,
        locale: ContentLocale, cacheChip: Bool = false
    ) -> (section: Section, shelf: JSON)? {
        let context = ItemContext(language: locale.hl)
        for wrapped in Renderers.sectionList(in: response)["contents"].array {
            if let (_, shelf) = wrapped.onlyValue, let section = Renderers.section(wrapped, context: context, mode: .radio, layout: layout) {
                if cacheChip {
                    // Keep the chip page with its continuation token so switching to a filter chip costs zero wire bytes
                    apiCache.storeSearchShelf(Self.chipPage(for: section, shelf: shelf), query: query, kind: kind, locale: locale)
                }
                return (section, shelf)
            }
        }
        return nil
    }

    private func topResult(_ query: String) async throws -> Section? {
        let locale = innerTube.currentLocale()
        let response = try await innerTube.post(
            "search", body: ["query": query], authenticated: false, fieldMask: FieldMasks.searchTopResult, locale: locale
        )
        guard let lead = Renderers.section(Renderers.sectionList(in: response)["contents"][0], context: ItemContext(language: locale.hl)),
              case .cards(let cards) = lead, cards.layout == .top
        else { return nil }
        return lead
    }
}

public enum SearchKind: String, Codable, CaseIterable, Sendable {
    case songs, videos, artists, albums, playlists, podcasts, episodes
    /// The account's own matches, shelved as YouTube groups them
    case library, uploads

    public var scoped: Bool { self == .library || self == .uploads }

    var params: String {
        switch self {
        case .songs: "EgWKAQIIAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D"
        case .videos: "EgWKAQIQAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D"
        case .albums: "EgWKAQIYAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D"
        case .artists: "EgWKAQIgAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D"
        // YouTube Music's own playlists.
        case .playlists: "EgeKAQQoADgBahIQAxAEEAkQDhAKEAUQERAQEBU%3D"
        // The others' tail leaves these unfiltered
        case .podcasts: "EgWKAQJQAWoMEA4QChADEAQQCRAF"
        case .episodes: "EgWKAQJIAWoMEA4QChADEAQQCRAF"
        case .library: "agIYBA%3D%3D"
        case .uploads: "agIYAw%3D%3D"
        }
    }

    public var title: String {
        switch self {
        case .songs: String(localized: "Songs")
        case .videos: String(localized: "Videos")
        case .artists: String(localized: "Artists")
        case .albums: String(localized: "Albums")
        case .playlists: String(localized: "Playlists")
        case .podcasts: String(localized: "Podcasts")
        case .episodes: String(localized: "Episodes")
        case .library: String(localized: "Library")
        case .uploads: String(localized: "Uploads")
        }
    }
}

extension Section {
    /// Drops the "Show all" a search shelf links to.
    func retitled(_ title: String) -> Section {
        switch self {
        case .tracks(var section):
            section.title = title
            section.more = nil
            return .tracks(section)
        case .cards(var section):
            section.title = title
            section.more = nil
            return .cards(section)
        }
    }

    /// Grid layout without a section heading for a single-kind search chip page
    var asSearchChip: Section {
        switch self {
        case .tracks(var section):
            section.title = ""
            section.more = nil
            return .tracks(section)
        case .cards(var section):
            section.title = ""
            section.more = nil
            section.layout = .grid
            return .cards(section)
        }
    }
}
