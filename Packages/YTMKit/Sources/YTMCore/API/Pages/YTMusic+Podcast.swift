import Foundation

extension YTMusic {
    /// The show page's header, episodes from its playlist for exact lengths and dates
    func podcastPage(_ id: String) async throws -> Page {
        async let show = try? asAccount(true) { try await self.innerTube.browse(Renderers.showPrefix + id, authenticated: $0) }
        var page = try await playlistPage(id)
        if let response = await show?.response, let header = Renderers.podcastHeader(response, id: id, episodes: page.header) {
            page.header = header
        } else {
            // The playlist's header stands in
            page.header?.label = String(localized: "Podcast")
            page.header?.radioId = nil
        }
        return page
    }
}

extension Page {
    /// Past the playlist cap the oldest episodes never load, so oldest first would mislead, YouTube's count
    /// telling from the first batch
    public var sortsOldestFirst: Bool {
        max(header?.count ?? 0, headerTracks.count) < YTMusic.playlistLimit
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
