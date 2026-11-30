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
