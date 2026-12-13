import Foundation

extension YTMusic {
    static let playlistLimit = 500

    /// An endless RD mix stops at `playlistLimit`, real playlists (Liked music passes 5000) get a backstop past any real one
    static func cap(for id: String) -> Int {
        id.hasPrefix("RD") ? playlistLimit : 50_000
    }

    func playlistPage(_ id: String, locale: ContentLocale? = nil) async throws -> Page {
        let locale = locale ?? innerTube.currentLocale()
        return try Renderers.playlistPage(
            try await playlistResponse(id, asOwner: true, fieldMask: FieldMasks.playlistPage(authenticated:), locale: locale),
            id: id, language: locale.hl
        )
    }

    func playlistTracks(_ id: String, limit: Int, asOwner: Bool, whole: Bool = false, locale: ContentLocale? = nil) async throws -> [Track] {
        let locale = locale ?? innerTube.currentLocale()
        let shelf = Renderers.trackShelf(in: try await playlistResponse(
            id, asOwner: asOwner, fieldMask: { FieldMasks.playlistTracks(authenticated: $0) }, locale: locale
        ))
        var seen = Set<String>()
        var (tracks, fetched) = Renderers.playlistRows(shelf["contents"].array, language: locale.hl, seen: &seen)
        var token = Renderers.continuation(shelf)
        var followed = Set<String>()
        while let current = token, fetched < limit, followed.insert(current).inserted {
            let before = seen.count
            guard let batch = try await playlistBatch(
                after: current, asOwner: asOwner, fieldMask: { FieldMasks.playlistTracks(authenticated: $0) }, locale: locale, seen: &seen
            ) else {
                if whole { throw YTMError(.network, String(localized: "The whole playlist couldn't be loaded.")) }
                break
            }
            guard !Renderers.wentRound(fetched: batch.fetched, kept: batch.tracks.count, newEntries: seen.count > before) else { break }
            tracks += batch.tracks
            // A page all greyed out still leads on, and still counts so the cap bounds the walk
            fetched += max(batch.fetched, 1)
            token = batch.next
        }
        return tracks
    }

    /// Reads only video IDs from a playlist so `addMissing` avoids pulling titles, thumbnails and artist runs
    func playlistVideoIds(_ id: String, limit: Int, asOwner: Bool, whole: Bool = false, locale: ContentLocale? = nil) async throws -> Set<String> {
        let locale = locale ?? innerTube.currentLocale()
        let shelf = Renderers.trackShelf(in: try await playlistResponse(
            id, asOwner: asOwner, fieldMask: FieldMasks.videoIdsOnly(authenticated:), locale: locale
        ))
        var seen = Set<String>()
        let first = Renderers.playlistVideoIds(shelf["contents"].array, seen: &seen)
        var ids = Set(first.ids)
        var fetched = first.fetched
        var token = Renderers.continuation(shelf)
        var followed = Set<String>()
        while let current = token, fetched < limit, followed.insert(current).inserted {
            let response: JSON
            do {
                response = try await asAccount(asOwner) {
                    try await self.innerTube.continuation(
                        current, authenticated: $0, fieldMask: FieldMasks.videoIdsOnly(authenticated: $0), locale: locale
                    )
                }.response
            } catch {
                try Task.checkCancellation()
                if whole { throw YTMError(.network, String(localized: "The whole playlist couldn't be loaded.")) }
                break
            }
            let (items, next) = Renderers.continuationItems(in: response)
            let batch = Renderers.playlistVideoIds(items, seen: &seen)
            // Every new entry keeps its id here, so nothing kept means nothing new
            guard !Renderers.wentRound(fetched: batch.fetched, kept: batch.ids.count, newEntries: false) else { break }
            ids.formUnion(batch.ids)
            fetched += max(batch.fetched, 1)
            token = next
        }
        return ids
    }

    func playlistBatch(
        after token: String, asOwner: Bool, entries: Bool = false, fieldMask: ((Bool) -> String)? = nil,
        locale: ContentLocale? = nil, seen: inout Set<String>
    ) async throws -> (tracks: [Track], fetched: Int, next: String?)? {
        do {
            let locale = locale ?? innerTube.currentLocale()
            let response = try await asAccount(asOwner) {
                try await self.innerTube.continuation(token, authenticated: $0, fieldMask: fieldMask?($0), locale: locale)
            }.response
            let (items, next) = Renderers.continuationItems(in: response)
            let batch = Renderers.playlistRows(items, entries: entries, language: locale.hl, seen: &seen)
            return (batch.tracks, batch.fetched, next)
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private func playlistResponse(
        _ id: String, asOwner: Bool, fieldMask: ((Bool) -> String)? = nil, locale: ContentLocale
    ) async throws -> JSON {
        try await asAccount(asOwner) {
            try await self.innerTube.browse("VL" + id, authenticated: $0, fieldMask: fieldMask?($0), locale: locale)
        }.response
    }

    /// With `asOwner`, asks as the account, then signed out should that fail, so a stale cookie still opens public
    /// pages; the first failure is reported. `signedIn` says whether the answer really was the account's.
    func asAccount(_ asOwner: Bool, _ request: (Bool) async throws -> JSON) async throws -> (response: JSON, signedIn: Bool) {
        guard asOwner else { return (try await request(false), false) }
        let signedIn = await auth.isSignedIn
        do {
            let response = try await request(signedIn)
            return (response, signedIn && !Renderers.answeredSignedOut(response))
        } catch {
            try Task.checkCancellation()
            guard signedIn, let signedOut = try? await request(false) else { throw error }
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

    static func playlistVideoIds(_ items: [JSON], seen: inout Set<String>) -> (ids: [String], fetched: Int) {
        var ids: [String] = []
        ids.reserveCapacity(items.count)
        var fetched = 0
        for item in items {
            let row = item["musicResponsiveListItemRenderer"]
            let multi = item["musicMultiRowListItemRenderer"]
            let entry = row["playlistItemData", "playlistSetVideoId"].string
                ?? multi["onTap", "watchEndpoint", "videoId"].string
            let videoId = row["playlistItemData", "videoId"].string
                ?? row["overlay", "musicItemThumbnailOverlayRenderer", "content", "musicPlayButtonRenderer", "playNavigationEndpoint", "watchEndpoint", "videoId"].string
                ?? multi["onTap", "watchEndpoint", "videoId"].string
            guard let videoId, !videoId.isEmpty else { continue }
            fetched += 1
            if entry.map({ seen.insert($0).inserted }) ?? true {
                ids.append(videoId)
            }
        }
        return (ids, fetched)
    }

    /// A batch with rows but nothing kept and no new entry means the tokens looped back to songs listed before.
    static func wentRound(fetched: Int, kept: Int, newEntries: Bool) -> Bool {
        fetched > 0 && kept == 0 && !newEntries
    }

    /// `page` with the batch `YTMusic.playlistBatch` fetched after the last of `followed`, and the next step if one is
    /// due. `fetched`, the tracks before this batch with repeats, counts towards `YTMusic.cap(for:)`.
    static func addingBatch(
        _ batch: (tracks: [Track], fetched: Int, next: String?), to page: Page, followed: Set<String>,
        seen: Set<String>, newEntries: Bool, fetched: Int
    ) -> Page {
        var page = page
        page.more = nil
        guard case .tracks(var section)? = page.sections.first else { return page }
        section.tracks += batch.tracks
        page.sections[0] = .tracks(section)
        // A batch all greyed out still leads on, counted so the cap bounds it
        let total = fetched + max(batch.fetched, 1)
        if let next = batch.next, !followed.contains(next),
           total < YTMusic.cap(for: page.header?.playlistId ?? ""),
           !wentRound(fetched: batch.fetched, kept: batch.tracks.count, newEntries: newEntries) {
            page.more = .tracks(token: next, seen: seen, fetched: total, followed: followed)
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
