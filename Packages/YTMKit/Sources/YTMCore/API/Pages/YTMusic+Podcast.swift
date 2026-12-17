import Foundation

extension YTMusic {
    func podcastPage(_ id: String) async throws -> Page {
        let locale = innerTube.currentLocale()
        async let show = try? asAccount(true) {
            try await self.innerTube.browse(
                Renderers.showPrefix + id, authenticated: $0,
                fieldMask: FieldMasks.podcastHeader(authenticated: $0), locale: locale
            )
        }
        var page = try await playlistPage(id, locale: locale)
        let showResponse = await show?.response
        try Task.checkCancellation()
        if let response = showResponse, let header = Renderers.podcastHeader(response, id: id, episodes: page.header) {
            page.header = header
        } else {
            page.header?.label = String(localized: "Podcast")
            page.header?.radioId = nil
        }
        return page
    }

    func podcastsPage(_ header: PageHeader, _ sorts: [LibraryList: LibrarySort], locale: ContentLocale? = nil) async throws -> Page {
        let locale = locale ?? innerTube.currentLocale()
        async let new = try? playlistFirstBatch(BuiltInPlaylist.newEpisodes, locale: locale)
        let shows = try await libraryCards(libraryShelf(.podcasts, sorts, locale: locale), all: true, locale: locale).filter { $0.id != BuiltInPlaylist.newEpisodes }
        let episodes = await new
        try Task.checkCancellation()
        let sections: [Section?] = [
            .tracks(
                String(localized: "New episodes"), episodes?.tracks ?? [], mode: .section,
                more: episodes?.hasMore == true ? .playlist(BuiltInPlaylist.newEpisodes) : nil
            ),
            .cards(String(localized: "Your shows"), shows, layout: .grid),
        ]
        return Page(header: header, sections: sections.compactMap(\.self))
    }
}

extension Page {
    private static let podcastRows = 10

    /// Library's Podcasts page, episodes left part way leading and new ones newest first without those listened or
    /// leading, each cut to a few
    public func withEpisodes(started: [Track], listened: Set<String>) -> Page {
        var page = episodes(oldestFirst: false)
        if case .tracks(var new)? = page.sections.first {
            let leading = Set(started.lazy.prefix(Self.podcastRows).map(\.id))
            new.tracks.removeAll { listened.contains($0.id) || leading.contains($0.id) }
            if new.tracks.count > Self.podcastRows {
                new.tracks.removeLast(new.tracks.count - Self.podcastRows)
                new.more = .playlist(BuiltInPlaylist.newEpisodes)
            }
            if new.tracks.isEmpty { page.sections.removeFirst() } else { page.sections[0] = .tracks(new) }
        }
        if let resume = Section.tracks(String(localized: "Continue listening"), Array(started.prefix(Self.podcastRows)), mode: .section) {
            page.sections.insert(resume, at: 0)
        }
        return page
    }

    /// Past the playlist cap the oldest episodes never load, so oldest first would mislead, YouTube's count
    /// telling from the first batch
    public var sortsOldestFirst: Bool {
        max(header?.count ?? 0, headerTracks.count) < YTMusic.cap(for: header?.playlistId ?? "")
    }

    /// A show's episodes by day once all have loaded, as YouTube's order isn't strictly by date, undated ones
    /// keeping their places and ties YouTube's order
    public func episodes(oldestFirst: Bool) -> Page {
        guard more == nil, case .tracks(var shown)? = sections.first else { return self }
        let oldest = oldestFirst && sortsOldestFirst
        let dated = shown.tracks.indices.compactMap { at in shown.tracks[at].published.map { (at: at, day: $0) } }
        let order = dated.sorted { a, b in
            if a.day == b.day { return a.at < b.at }
            return oldest ? a.day < b.day : a.day > b.day
        }
        // Already in order, the page stays uncopied
        guard zip(dated, order).contains(where: { $0.at != $1.at }) else { return self }
        let tracks = shown.tracks
        for (slot, from) in zip(dated, order) { shown.tracks[slot.at] = tracks[from.at] }
        var page = self
        page.sections[0] = .tracks(shown)
        return page
    }

    /// A show's episodes without those in `listened`, the list kept though emptied as the header plays it
    public func leavingOut(listened: Set<String>) -> Page {
        guard case .tracks(var shown)? = sections.first, shown.tracks.contains(where: { listened.contains($0.id) }) else { return self }
        shown.tracks.removeAll { listened.contains($0.id) }
        var page = self
        page.sections[0] = .tracks(shown)
        return page
    }

    /// Hide podcasts takes shows and episodes off, Library's Podcasts list whole as its cards can be playlists, and
    /// any list it empties as what is left behind its link is more of the same
    public func leavingOutPodcasts(on route: Route) -> Page {
        let hasAny = sections.contains { section in
            if route == .library, LibraryList(section, on: route) == .podcasts { return true }
            return switch section {
            case .tracks(let list): list.tracks.contains(where: \.isEpisode)
            case .cards(let list): list.cards.contains(where: \.isPodcast)
            }
        }
        guard hasAny else { return self }
        var page = self
        page.sections = sections.compactMap { section in
            if route == .library, LibraryList(section, on: route) == .podcasts { return nil }
            switch section {
            case .tracks(var list) where list.tracks.contains(where: \.isEpisode):
                list.tracks.removeAll(where: \.isEpisode)
                return list.tracks.isEmpty ? nil : .tracks(list)
            case .cards(var list) where list.cards.contains(where: \.isPodcast):
                list.cards.removeAll(where: \.isPodcast)
                return list.cards.isEmpty ? nil : .cards(list)
            default:
                return section
            }
        }
        return page
    }
}

extension Card {
    /// A show, an episode's tile, Episodes for later or New episodes
    public var isPodcast: Bool {
        kind == .podcast || track?.isEpisode == true
            || kind == .playlist && (id == BuiltInPlaylist.episodesForLater || id == BuiltInPlaylist.newEpisodes)
    }
}

extension Renderers {
    /// Saved and counted as its playlist, nil without a title
    static func podcastHeader(_ response: JSON, id: String, episodes: PageHeader?) -> PageHeader? {
        let header = detailHeader(in: response)
        guard let title = header["title"].text, !title.isEmpty else { return nil }
        var podcast = PageHeader(
            label: String(localized: "Podcast"), title: title, subtitle: header["straplineTextOne"].text ?? "", meta: episodes?.meta ?? "",
            description: description(header), thumbnail: Thumbnail.pick(Thumbnail.list(in: header), edge: Thumbnail.header),
            playlistId: id
        )
        podcast.count = episodes?.count
        podcast.saved = saved(header)
        return podcast
    }
}
