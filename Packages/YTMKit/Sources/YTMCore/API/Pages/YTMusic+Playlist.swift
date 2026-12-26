import Foundation

/// A playlist's first IDs and song count, which differ once its songs do. A change past the first batch shows by the count alone
public struct PlaylistStamp: Codable, Equatable, Sendable {
    let ids: [String]
    public let count: Int?

    public init(ids: [String], count: Int?) {
        self.ids = ids
        self.count = count
    }

    /// Whether `tracks` are already the playlist's, so needn't load. Never so with songs YouTube greys out, which it counts
    public func matches(_ tracks: [Track]) -> Bool {
        count == tracks.count && ids.elementsEqual(tracks.prefix(ids.count).lazy.map(\.id))
    }
}

/// The list led back to songs already read before giving every one YouTube counts, so `tracks` may lack some
public struct PlaylistCutShort: LocalizedError {
    public let tracks: [Track]
    public var errorDescription: String? { String(localized: "The whole playlist couldn't be loaded.") }

    package init(tracks: [Track]) { self.tracks = tracks }
}

extension YTMusic {
    static let playlistLimit = 500

    /// An endless RD mix stops at `playlistLimit`, real playlists (Liked music passes 5000) get a backstop past any real one
    static func cap(for id: String) -> Int {
        isMix(id) ? playlistLimit : 50_000
    }

    /// Made afresh with no set length, unlike YouTube Music's own `RDCLAK` playlists
    static func isMix(_ id: String) -> Bool { id.hasPrefix("RD") && !id.hasPrefix("RDCLAK") }

    func playlistPage(_ id: String, locale: ContentLocale? = nil) async throws -> Page {
        let locale = locale ?? innerTube.currentLocale()
        return try Renderers.playlistPage(
            try await playlistResponse(id, asOwner: true, fieldMask: FieldMasks.playlistPage(authenticated:), locale: locale),
            id: id, language: locale.hl
        )
    }

    /// First batch of tracks and whether more follow, skipping the header when callers discard it
    func playlistFirstBatch(_ id: String, locale: ContentLocale) async throws -> (tracks: [Track], hasMore: Bool) {
        let shelf = Renderers.trackShelf(in: try await playlistResponse(
            id, asOwner: true, fieldMask: FieldMasks.playlistTracks(authenticated:), locale: locale
        ))
        var seen = Set<String>()
        let (tracks, _) = Renderers.playlistRows(shelf["contents"].elements, language: locale.hl, seen: &seen)
        return (tracks, !tracks.isEmpty && Renderers.continuation(shelf) != nil)
    }

    func playlistTracks(_ id: String, limit: Int, asOwner: Bool, whole: Bool = false, locale: ContentLocale? = nil) async throws -> [Track] {
        let locale = locale ?? innerTube.currentLocale()
        // A whole read holds to the account if there is one, one begun signed out reads the public list
        let strict = whole ? await auth.isSignedIn : false
        let shelf = Renderers.trackShelf(in: try await playlistResponse(
            id, asOwner: asOwner, strict: strict, fieldMask: FieldMasks.playlistTracks(authenticated:), locale: locale
        ))
        var seen = Set<String>()
        var (tracks, fetched) = Renderers.playlistRows(shelf["contents"].elements, language: locale.hl, seen: &seen)
        var token = Renderers.continuation(shelf)
        var followed = Set<String>()
        var endedEmpty = false
        while let current = token, fetched < limit, followed.insert(current).inserted {
            let before = seen.count
            guard let batch = try await playlistBatch(
                after: current, asOwner: asOwner, strict: strict, locale: locale, seen: &seen
            ) else {
                if whole { throw YTMError(.network, String(localized: "The whole playlist couldn't be loaded.")) }
                break
            }
            guard !Renderers.wentRound(fetched: batch.fetched, kept: batch.tracks.count, newEntries: seen.count > before) else { break }
            tracks += batch.tracks
            // A page all greyed out still leads on, counted as a full one so the cap soon ends the walk
            fetched += batch.fetched > 0 ? batch.fetched : 100
            token = batch.next
            endedEmpty = batch.fetched == 0
        }
        // Went round, reached the cap or got an empty batch, so only YouTube's count tells whether that was every entry
        if whole, token != nil || endedEmpty, !Self.isMix(id) {
            let count = (try? await playlistStamp(id))?.count ?? .max
            try Task.checkCancellation()
            if max(seen.count, tracks.count) < count { throw PlaylistCutShort(tracks: tracks) }
        }
        return tracks
    }

    /// Reads only video IDs from a whole playlist so `addMissing` avoids pulling titles, thumbnails and artist runs
    func playlistVideoIds(_ id: String, limit: Int) async throws -> Set<String> {
        let locale = innerTube.currentLocale()
        let strict = await auth.isSignedIn
        let shelf = Renderers.trackShelf(in: try await playlistResponse(
            id, asOwner: true, strict: strict, fieldMask: FieldMasks.videoIdsOnly(authenticated:), locale: locale
        ))
        var seen = Set<String>()
        let first = Renderers.playlistVideoIds(shelf["contents"].elements, seen: &seen)
        var ids = Set(first.ids)
        var fetched = first.fetched
        var token = Renderers.continuation(shelf)
        var followed = Set<String>()
        while let current = token, fetched < limit, followed.insert(current).inserted {
            let response: JSON
            do {
                response = try await asAccount(true, strict: strict) {
                    try await self.sharedBatch(
                        current, authenticated: $0, fieldMask: FieldMasks.videoIdsContinuation(authenticated: $0), locale: locale
                    )
                }.response
            } catch {
                try Task.checkCancellation()
                throw YTMError(.network, String(localized: "The whole playlist couldn't be loaded."))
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

    /// One small request, however long the playlist
    @concurrent
    public func playlistStamp(_ id: String) async throws -> PlaylistStamp {
        let response = try await playlistResponse(
            id, asOwner: true, strict: await auth.isSignedIn, fieldMask: FieldMasks.playlistStamp(authenticated:), locale: innerTube.currentLocale()
        )
        guard let stamp = Renderers.playlistStamp(response) else {
            throw YTMError(.notFound, String(localized: "This playlist isn't available."))
        }
        return stamp
    }

    func playlistBatch(
        after token: String, asOwner: Bool, strict: Bool = false, entries: Bool = false, includeDeleteMenu: Bool = false,
        locale: ContentLocale, seen: inout Set<String>
    ) async throws -> (tracks: [Track], fetched: Int, next: String?)? {
        do {
            let response = try await asAccount(asOwner, strict: strict) {
                let mask = FieldMasks.playlistContinuation(authenticated: $0, includeDeleteMenu: includeDeleteMenu)
                return try await self.sharedBatch(token, authenticated: $0, fieldMask: mask, locale: locale)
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
        _ id: String, asOwner: Bool, strict: Bool = false, fieldMask: (Bool) -> String, locale: ContentLocale
    ) async throws -> JSON {
        try await asAccount(asOwner, strict: strict) {
            try await self.innerTube.browse("VL" + id, authenticated: $0, fieldMask: fieldMask($0), locale: locale)
        }.response
    }

    /// With `asOwner`, asks as the account, then signed out should that fail, so a stale cookie still opens public
    /// pages; the first failure is reported. `signedIn` says whether the answer really was the account's.
    /// `strict` takes no answer but the account's, as YouTube leaves songs out of a signed-out one
    func asAccount(
        _ asOwner: Bool, strict: Bool = false, _ request: (Bool) async throws -> JSON
    ) async throws -> (response: JSON, signedIn: Bool) {
        guard asOwner else { return (try await request(false), false) }
        let signedIn = await auth.isSignedIn
        do {
            let response = try await request(signedIn)
            let answered = signedIn && !Renderers.answeredSignedOut(response)
            guard answered || !strict else {
                throw YTMError(.notSignedIn, String(localized: "The whole playlist couldn't be loaded."))
            }
            return (response, answered)
        } catch {
            try Task.checkCancellation()
            guard !(error is CancellationError), (error as? YTMError)?.kind != .network, signedIn, !strict else { throw error }
            let signedOut = try? await request(false)
            try Task.checkCancellation()
            guard let signedOut else { throw error }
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
        let (tracks, fetched) = playlistRows(shelf["contents"].elements, entries: own, language: language, seen: &seen)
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

    static func playlistRows<Items: Collection>(
        _ items: Items, entries: Bool = false, language: String = InnerTube.english, seen: inout Set<String>
    ) -> (tracks: [Track], fetched: Int) where Items.Element == JSON {
        let context = ItemContext(entries: entries, language: language)
        var tracks: [Track] = []
        tracks.reserveCapacity(items.count)
        var skipped = 0
        for item in items {
            let entry = item["musicResponsiveListItemRenderer", "playlistItemData", "playlistSetVideoId"].string
                ?? item["musicMultiRowListItemRenderer", "onTap", "watchEndpoint", "videoId"].string
            guard entry.map({ seen.insert($0).inserted }) ?? true else {
                skipped += 1
                continue
            }
            if case .track(let track)? = Self.item(item, context: context) {
                tracks.append(track)
            }
        }
        return (tracks, tracks.count + skipped)
    }

    static func playlistVideoIds<Items: Collection>(_ items: Items, seen: inout Set<String>) -> (ids: [String], fetched: Int) where Items.Element == JSON {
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

    /// Nil without a song, as a refused or empty answer tells nothing
    static func playlistStamp(_ response: JSON) -> PlaylistStamp? {
        var seen = Set<String>()
        let ids = playlistVideoIds(trackShelf(in: response)["contents"].elements, seen: &seen).ids
        return ids.isEmpty ? nil : PlaylistStamp(ids: ids, count: trackCount(detailHeader(in: response)))
    }

    /// A batch with rows but nothing kept and no new entry means the tokens looped back to songs listed before.
    static func wentRound(fetched: Int, kept: Int, newEntries: Bool) -> Bool {
        fetched > 0 && kept == 0 && !newEntries
    }

    /// `page` with the batch `YTMusic.playlistBatch` fetched for its `more`, and the next step if one is due.
    /// `seen` is `more`'s with the batch's entries added.
    static func addingBatch(
        _ batch: (tracks: [Track], fetched: Int, next: String?), to page: Page, seen: Set<String>
    ) -> Page {
        guard case .tracks(let token, let seenBefore, let fetched, var followed)? = page.more else { return page }
        var page = page
        page.more = nil
        guard case .tracks(var section)? = page.sections.first else { return page }
        followed.insert(token)
        section.tracks += batch.tracks
        page.sections[0] = .tracks(section)
        // A batch all greyed out still leads on, counted so the cap bounds it
        let total = fetched + (batch.fetched > 0 ? batch.fetched : 100)
        if let next = batch.next, !followed.contains(next),
           total < YTMusic.cap(for: page.header?.playlistId ?? ""),
           !wentRound(fetched: batch.fetched, kept: batch.tracks.count, newEntries: seen.count > seenBefore.count) {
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
