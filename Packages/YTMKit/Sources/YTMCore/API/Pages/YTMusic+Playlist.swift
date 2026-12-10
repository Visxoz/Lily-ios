import Foundation

extension YTMusic {
    static let playlistLimit = 500

    func playlistPage(_ id: String, locale: ContentLocale? = nil) async throws -> Page {
        let locale = locale ?? innerTube.currentLocale()
        return try Renderers.playlistPage(try await playlistResponse(id, asOwner: true, locale: locale), id: id, language: locale.hl)
    }

    func playlistTracks(_ id: String, limit: Int, asOwner: Bool, whole: Bool = false, locale: ContentLocale? = nil) async throws -> [Track] {
        let locale = locale ?? innerTube.currentLocale()
        let shelf = Renderers.trackShelf(in: try await playlistResponse(
            id, asOwner: asOwner, fieldMask: FieldMasks.playlistTracks, locale: locale
        ))
        var seen = Set<String>()
        var (tracks, fetched) = Renderers.playlistRows(shelf["contents"].array, language: locale.hl, seen: &seen)
        var token = Renderers.continuation(shelf)
        while let current = token, fetched < limit {
            guard let batch = try await playlistBatch(
                after: current, asOwner: asOwner, fieldMask: FieldMasks.playlistTracks, locale: locale, seen: &seen
            ) else {
                if whole { throw YTMError(.network, String(localized: "The whole playlist couldn't be loaded.")) }
                break
            }
            guard batch.fetched > 0 else { break }
            tracks += batch.tracks
            fetched += batch.fetched
            token = batch.next
        }
        return tracks
    }

    func playlistBatch(
        after token: String, asOwner: Bool, entries: Bool = false, fieldMask: String? = nil, locale: ContentLocale? = nil, seen: inout Set<String>
    ) async throws -> (tracks: [Track], fetched: Int, next: String?)? {
        do {
            let locale = locale ?? innerTube.currentLocale()
            let response = try await asAccount(asOwner) {
                try await self.innerTube.continuation(token, authenticated: $0, fieldMask: fieldMask, locale: locale)
            }.response
            let (items, next) = Renderers.continuationItems(in: response)
            let batch = Renderers.playlistRows(items, entries: entries, language: locale.hl, seen: &seen)
            return (batch.tracks, batch.fetched, next)
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private func playlistResponse(_ id: String, asOwner: Bool, fieldMask: String? = nil, locale: ContentLocale) async throws -> JSON {
        try await asAccount(asOwner) {
            try await self.innerTube.browse("VL" + id, authenticated: $0, fieldMask: fieldMask, locale: locale)
        }.response
    }

    /// With `asOwner`, asks as the account, then signed out should that fail, so a stale cookie still opens public
    /// pages; the first failure is reported. `signedIn` says whether the answer really was the account's.
    func asAccount(_ asOwner: Bool, _ request: (Bool) async throws -> JSON) async throws -> (response: JSON, signedIn: Bool) {
        guard asOwner else { return (try await request(false), false) }
        let signedIn = await auth.isSignedIn
        do {
            let response = try await request(true)
            return (response, signedIn && !Renderers.answeredSignedOut(response))
        } catch {
            try Task.checkCancellation()
            guard await auth.isSignedIn, let signedOut = try? await request(false) else { throw error }
            return (signedOut, false)
        }
    }
}

extension Renderers {
    static func playlistPage(_ response: JSON, id: String, language: String = InnerTube.english) throws -> Page {
        let header = detailHeader(in: response)
        let shelf = trackShelf(in: response)
        guard header.exists || shelf.exists else {
            throw YTMError(.notFound, String(localized: "This playlist isn't available."))
        }
        let ownership = ownership(in: response)
        let own = ownership.editable && id.hasPrefix("PL")
        var seen = Set<String>()
        let (tracks, fetched) = playlistRows(shelf["contents"].array, entries: own, language: language, seen: &seen)
        let token = continuation(shelf)
        // An empty batch ends the list too
        let whole = token == nil || tracks.isEmpty
        // The whole list's count is worth reading only when this batch isn't all of it.
        let count = whole ? tracks.count : trackCount(header)
        var pageHeader = PageHeader(
            label: String(localized: "Playlist"),
            // Album playlists can come without a header; their tracks name the album.
            title: header["title"].text ?? tracks.first?.album?.name ?? "",
            subtitle: playlistOwner(header) ?? "",
            meta: Formatting.playlistMeta(count: count, tracks: tracks, whole: whole),
            description: description(header),
            thumbnail: Thumbnail.pick(Thumbnail.list(in: header), edge: Thumbnail.header),
            // Episodes for later even when empty
            radioId: tracks.areEpisodes || id == BuiltInPlaylist.episodesForLater ? nil : YTMusic.radioId(forPlaylist: id),
            playlistId: id
        )
        pageHeader.count = count
        if own {
            pageHeader.editable = true
            pageHeader.privacy = ownership.privacy
        }
        pageHeader.saved = saved(header)
        return Page(
            header: pageHeader,
            sections: [Section.tracks("", tracks, mode: .section)].compactMap(\.self),
            more: whole ? nil : token.map { .tracks(token: $0, seen: seen, fetched: fetched) }
        )
    }

    static func playlistRows(
        _ items: [JSON], entries: Bool = false, language: String = InnerTube.english, seen: inout Set<String>
    ) -> (tracks: [Track], fetched: Int) {
        let rows = items.filter { item in
            let entry = item["musicResponsiveListItemRenderer", "playlistItemData", "playlistSetVideoId"].string
                ?? item["musicMultiRowListItemRenderer", "onTap", "watchEndpoint", "videoId"].string
            return entry.map { seen.insert($0).inserted } ?? true
        }
        let tracks = tracks(rows, context: ItemContext(entries: entries, language: language))
        return (tracks, tracks.count + items.count - rows.count)
    }

    /// `page` with a later batch from `YTMusic.playlistBatch` and the next step, if one is due. A batch of only
    /// repeats carries on, as the next may hold new songs. `fetched`, the tracks before this batch with repeats,
    /// counts towards `YTMusic.playlistLimit`.
    static func addingBatch(
        _ batch: (tracks: [Track], fetched: Int, next: String?), to page: Page, seen: Set<String>, fetched: Int
    ) -> Page {
        var page = page
        page.more = nil
        guard case .tracks(var section)? = page.sections.first else { return page }
        section.tracks += batch.tracks
        page.sections[0] = .tracks(section)
        let total = fetched + batch.fetched
        if let next = batch.next, batch.fetched > 0, total < YTMusic.playlistLimit {
            page.more = .tracks(token: next, seen: seen, fetched: total)
        }
        if page.header != nil {
            // YouTube's count if it gave one, else once all loaded
            let whole = page.more == nil
            let count = whole || page.header?.count != nil ? max(page.header?.count ?? 0, section.tracks.count) : nil
            page.header?.count = count
            page.header?.meta = Formatting.playlistMeta(count: count, tracks: section.tracks, whole: whole)
        }
        return page
    }

    /// The channel the facepile links to, else the one in the strapline or subtitle. YouTube Music's own playlists
    /// name none.
    private static func playlistOwner(_ header: JSON) -> String? {
        let facepile = header["facepile", "avatarStackViewModel"]
        guard facepile.exists else {
            return linkedArtists(header.first("straplineTextOne", "subtitle").runs).first?.name
        }
        let onTap = facepile["rendererContext", "commandContext", "onTap", "innertubeCommand"]
        guard case (.artist, _)? = page(onTap) else { return nil }
        return facepile["text", "content"].string
    }
}
