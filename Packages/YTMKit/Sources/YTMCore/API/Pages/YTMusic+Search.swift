import Foundation

extension YTMusic {
    /// Only Songs has to arrive, don't keep the page waiting on a retry for an optional shelf
    func searchPage(_ query: String, reload: Bool, onScroll: Bool) async throws -> Page {
        let request = try SearchRequest(query, api: self, reload: reload)
        async let top = try? request.shelves(nil)
        async let songs = request.shelves(.songs, retries: InnerTube.retries)
        // A refresh replaces every shelf, even those still below the fold
        if onScroll, !reload, try await !songs.isEmpty {
            return try await Self.searchResults(query, first: (top ?? []) + songs, remaining: nil, onScroll: true)
        }
        async let rest = request.remainingShelves()
        return try await Self.searchResults(query, first: (top ?? []) + songs, remaining: rest, onScroll: onScroll)
    }

    /// A refresh that missed the other shelves can try again as they scroll into view.
    static func searchResults(_ query: String, first: [Section], remaining: [Section]?, onScroll: Bool) throws -> Page {
        try Task.checkCancellation()
        let sections = first + (remaining ?? [])
        guard !sections.isEmpty else { throw YTMError(.notFound, Self.noResults(query)) }
        return Page(sections: sections, more: onScroll && remaining == nil ? .searchShelves(query: query) : nil)
    }

    func remainingSearchShelves(_ query: String) async throws -> [Section]? {
        let request = try SearchRequest(query, api: self, reload: false)
        let shelves = await request.remainingShelves()
        try Task.checkCancellation()
        return shelves
    }

    func search(_ query: String, _ kind: SearchKind, retries: Int = InnerTube.retries, bulk: Bool = true) async throws -> Section? {
        try await SearchRequest(query, api: self, reload: false).shelves(kind, retries: retries, bulk: bulk).first
    }

    func searchPage(_ query: String, _ kind: SearchKind, reload: Bool) async throws -> Page {
        let request = try SearchRequest(query, api: self, reload: reload)
        let locale = request.locale
        // The account's own matches change with its library, so only the app's page cache keeps them
        if kind.scoped {
            let response = try await accountRequest("Sign in to see your library and history.") {
                try await innerTube.post(
                    "search", body: ["query": query, "params": kind.params], authenticated: true,
                    fieldMask: FieldMasks.search(kind), locale: locale
                )
            }
            return try Self.scopedPage(response, query: query, language: locale.hl)
        }
        let page = try await request.page(kind, retries: InnerTube.retries)
        guard !page.sections.isEmpty else {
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
        return page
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
        guard !page.sections.isEmpty else { return (page, true) }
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
}

private struct SearchRequest: Sendable {
    let query: String
    let locale: ContentLocale
    let cache: APICache
    let tube: InnerTube
    let reload: Bool

    init(_ query: String, api: YTMusic, reload: Bool) throws {
        guard !JamInvite.isPrivateText(query) else { throw YTMError.unreadable }
        self.query = query
        cache = api.apiCache
        tube = api.innerTube
        locale = tube.currentLocale()
        self.reload = reload
    }

    func shelves(_ kind: SearchKind?, retries: Int = 0, bulk: Bool = false) async throws -> [Section] {
        let sections = try await page(kind, retries: retries, bulk: bulk).sections
        guard let kind else { return sections }
        return sections.map { $0.retitled(kind.title) }
    }

    /// If a request failed and nothing else turned up, scrolling back can try again
    func remainingShelves() async -> [Section]? {
        async let videos = try? shelves(.videos)
        async let artists = try? shelves(.artists)
        async let albums = try? shelves(.albums)
        async let playlists = try? shelves(.playlists)
        let replies = await [videos, artists, albums, playlists]
        let sections = replies.compactMap(\.self).flatMap(\.self)
        return sections.isEmpty && replies.contains(nil) ? nil : sections
    }

    func page(_ kind: SearchKind?, retries: Int, bulk: Bool = false) async throws -> Page {
        let key = SearchShelfKey(query: query, kind: kind, locale: locale)
        // Imports share a search already on screen without pushing other chips out of the cache
        return try await cache.searchShelves.value(
            for: key, reload: reload, keep: { !bulk && (kind == nil || !$0.sections.isEmpty) }
        ) {
            try await fetch(kind, retries: retries)
        }
    }

    private func fetch(_ kind: SearchKind?, retries: Int) async throws -> Page {
        var body = ["query": query]
        body["params"] = kind?.params
        let response = try await tube.post(
            "search", body: body, authenticated: false, needsVisitorData: false, retries: retries,
            fieldMask: FieldMasks.search(kind), locale: locale
        )
        let context = ItemContext(language: locale.hl)
        let shelves = Renderers.sectionList(in: response)["contents"]
        if kind == nil {
            guard response["contents"].exists else { throw YTMError.unreadable }
            guard let top = Renderers.section(shelves[0], context: context), case .cards(let cards) = top, cards.layout == .top
            else { return Page(sections: []) }
            return Page(sections: [top])
        }
        for wrapped in shelves.elements {
            if let (_, shelf) = wrapped.onlyValue, let section = Renderers.section(wrapped, context: context, mode: .radio) {
                return YTMusic.chipPage(for: section, shelf: shelf)
            }
        }
        return Page(sections: [])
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
            section.layout = .carousel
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
