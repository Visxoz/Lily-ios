import Foundation

extension YTMusic {
    func artistPage(_ id: String) async throws -> Page {
        let locale = innerTube.currentLocale()
        // One try alongside the artist, never in Low Data Mode, asked again below for an alias or a failure
        async let early = discography(of: id, early: true, locale: locale)
        let artist = try await self.artist(id, locale: locale)
        let first: JSON? = if artist.hasMore, artist.id == id { try? await early } else { nil }
        return try await Self.artistPage(for: artist) { own in
            let response = if let first { first } else { try await discography(of: own, locale: locale) }
            return try await releases(in: response, of: own, locale: locale)
        }
    }

    static func artistPage(
        for artist: ArtistDetails,
        discography: (String) async throws -> [ArtistRelease]
    ) async throws -> Page {
        var artist = artist
        // Skip the MPAD discography request when neither shelf advertises more releases
        if artist.hasMore {
            let all = try? await discography(artist.id)
            try Task.checkCancellation()
            if let all {
                artist.releases = mergedReleases(all, with: artist.releases)
            }
        }
        return artist.page
    }

    /// Keeps newest-first discography releases leading while preserving older albums shown on the artist page
    static func mergedReleases(_ discography: [ArtistRelease], with shown: [ArtistRelease]) -> [ArtistRelease] {
        guard !discography.isEmpty else { return shown }
        var seen = Set<String>()
        var merged: [ArtistRelease] = []
        merged.reserveCapacity(discography.count + shown.count)
        for release in discography where seen.insert(release.card.id).inserted {
            merged.append(release)
        }
        for release in shown where seen.insert(release.card.id).inserted {
            merged.append(release)
        }
        return merged
    }

    func artist(_ id: String, songsOnly: Bool = false, locale: ContentLocale? = nil) async throws -> ArtistDetails {
        let locale = locale ?? innerTube.currentLocale()
        let mask = songsOnly ? FieldMasks.artistSongs(authenticated:) : FieldMasks.artist(authenticated:)
        let artist = try await fetchArtist(id, mask: mask, locale: locale)
        // An alias can already carry the playable rows, the full page still needs the owner's buttons
        if artist.id == id || (songsOnly && !artist.songs.isEmpty) { return artist }
        return try await fetchArtist(artist.id, mask: mask, locale: locale)
    }

    func latestReleases(of id: String, locale: ContentLocale? = nil) async throws -> [ArtistRelease] {
        let locale = locale ?? innerTube.currentLocale()
        return try Renderers.artist(
            try await innerTube.browse(id, authenticated: false, fieldMask: FieldMasks.artistReleases, locale: locale),
            id: id, signedIn: false, language: locale.hl
        ).releases
    }

    /// Resolves artist portraits from disk cache first, then lightweight unauthenticated headers
    @concurrent
    public func artistThumbnails(for ids: [String], allowNetwork: Bool = true) async -> (found: [String: String], confirmedMissing: Set<String>) {
        var seen = Set<String>()
        let unique = ids.filter { !$0.isEmpty && $0.isYouTubeIDText && seen.insert($0).inserted }
        guard !unique.isEmpty else { return ([:], []) }
        let locale = allowNetwork ? innerTube.currentLocale() : nil
        var found: [String: String] = [:]
        var confirmedMissing = Set<String>()
        found.reserveCapacity(unique.count)
        await unique.concurrently(4) { [self] id -> (id: String, url: String?, confirmed: Bool) in
            guard !Task.isCancelled else { return (id, nil, false) }
            if !allowNetwork {
                if let cached = apiCache.artistThumbnails.cached(id) { return (id, cached, cached == nil) }
                if let saved = await savedArtistThumbnail(for: id) {
                    apiCache.artistThumbnails.store(saved, for: id)
                    return (id, saved, false)
                }
                return (id, nil, false)
            }
            guard let locale else { return (id, nil, false) }
            do {
                let url = try await artistThumbnail(id, locale: locale, followAlias: true)
                return (id, url, url == nil)
            } catch {
                // Transient errors stay unconfirmed so a later reconnect can retry
                return (id, nil, false)
            }
        } take: { result in
            if let url = result.url {
                found[result.id] = url
            } else if result.confirmed {
                confirmedMissing.insert(result.id)
            }
            return !Task.isCancelled
        }
        return (found, confirmedMissing)
    }

    private func savedArtistThumbnail(for id: String) async -> String? {
        guard let saved = await pages.cachedHeaderThumbnail(for: .artist(id)) else { return nil }
        return Thumbnail.allowedPortrait(saved)
    }

    private func artistThumbnail(_ id: String, locale: ContentLocale, followAlias: Bool) async throws -> String? {
        try await apiCache.artistThumbnails.value(for: id) { [self] in
            if let saved = await savedArtistThumbnail(for: id) { return saved }
            try Task.checkCancellation()
            let first = try await fetchArtistThumbnail(id, locale: locale)
            if first.thumbnail != nil || !followAlias || first.id == id || first.id.isEmpty || !first.id.isYouTubeIDText {
                return first.thumbnail
            }
            // Alias headers can omit artwork, so check the canonical artist once via its own cache entry
            return try await artistThumbnail(first.id, locale: locale, followAlias: false)
        }
    }

    private func fetchArtistThumbnail(_ id: String, locale: ContentLocale) async throws -> (id: String, thumbnail: String?) {
        let response = try await innerTube.browse(
            id, authenticated: false, fieldMask: FieldMasks.artistThumbnail, locale: locale
        )
        return Renderers.artistThumbnail(response, id: id)
    }

    private func fetchArtist(_ id: String, mask: (Bool) -> String, locale: ContentLocale) async throws -> ArtistDetails {
        let (response, signedIn) = try await asAccount(true) {
            try await self.innerTube.browse(id, authenticated: $0, fieldMask: mask($0), locale: locale)
        }
        return try Renderers.artist(response, id: id, signedIn: signedIn, language: locale.hl)
    }

    private func discography(of artistId: String, early: Bool = false, locale: ContentLocale) async throws -> JSON {
        try await innerTube.post(
            "browse", body: ["browseId": "MPAD" + artistId, "params": Self.newestFirst], authenticated: false,
            needsVisitorData: false, retries: early ? 0 : InnerTube.retries, allowsConstrained: !early,
            fieldMask: FieldMasks.artistDiscography, locale: locale
        )
    }

    private func releases(in response: JSON, of artistId: String, locale: ContentLocale) async throws -> [ArtistRelease] {
        let name = response["header", "musicHeaderRenderer", "title"].text ?? ""
        let context = ItemContext(artists: [ArtistRef(id: artistId, name: name)], language: locale.hl)
        var releases: [ArtistRelease] = []
        for grid in Renderers.sectionList(in: response)["contents"].array.map({ $0["gridRenderer"] }) where grid.exists {
            releases += grid["items"].array.compactMap { Renderers.release($0, context: context) }
            // Cap eager discography crawling to one continuation batch, "More" loads the rest
            try await following(
                token: Renderers.continuation(grid), authenticated: false, maxBatches: Self.discographyBatches,
                fieldMask: FieldMasks.gridContinuation, locale: locale
            ) { batch in
                releases += batch.compactMap { Renderers.release($0, context: context) }
            }
        }
        return releases
    }

    static let discographyBatches = 1

    /// The discography's params: every kind of release, newest first, as rustypipe's
    /// `albums_param(None, Some(AlbumOrder::Recency))`.
    private static let newestFirst = "ggMIegYQARoCAQI%3D"
}

extension Renderers {
    fileprivate static let singlesParams = "ggMIegYIAhoCAQI%3D"
    fileprivate static let albumsParams = "ggMIegYIARoCAQI%3D"
}

struct ArtistRelease: Sendable {
    var card: Card
    var type: AlbumType
}

struct ArtistDetails {
    /// Differs from the one asked for when that was an alias.
    var id: String
    var header: PageHeader
    var songs: [Track] = []
    var songsMore: Route?
    var releases: [ArtistRelease] = []
    var albumsMore: Route?
    var singlesMore: Route?
    var playlists: [Card] = []
    var related: [Card] = []

    var hasMore: Bool { albumsMore != nil || singlesMore != nil }

    var page: Page {
        let singles = releases.filter { $0.type == .single || $0.type == .ep }.map(\.card)
        let albums = releases.filter { $0.type != .single && $0.type != .ep }.map(\.card)
        let sections = [
            Section.tracks(String(localized: "Songs"), songs, mode: .section, more: songsMore),
            .cards(String(localized: "Albums"), albums, layout: .carousel, more: albumsMore),
            .cards(String(localized: "Singles & EPs"), singles, layout: .carousel, more: singlesMore),
            .cards(String(localized: "Featured on"), playlists, layout: .carousel),
            .cards(String(localized: "Fans might also like"), related, layout: .carousel),
        ]
        return Page(header: header, sections: sections.compactMap(\.self))
    }
}

extension Renderers {
    static func artist(_ response: JSON, id: String, signedIn: Bool, language: String = InnerTube.english) throws -> ArtistDetails {
        let header = response["header"].first("musicImmersiveHeaderRenderer", "musicVisualHeaderRenderer")
        guard let name = header["title"].text, !name.isEmpty else {
            throw YTMError(.notFound, String(localized: "This artist isn't available."))
        }
        let ownId = artistOwnId(in: header, fallback: id)
        let subscription = header["subscriptionButton", "subscribeButtonRenderer"]
        let subscribers = subscription["subscriberCountText"].text.flatMap { Formatting.count($0, language: language) }
        // The largest, whose wide size marks it as a banner for the image pipeline to ask for in its own shape.
        let banner = Thumbnail.list(in: header).array
            .max { ($0["width"].int ?? 0) < ($1["width"].int ?? 0) }?["url"].string
        var artist = ArtistDetails(id: ownId, header: PageHeader(
            label: String(localized: "Artist"),
            title: name,
            subtitle: subscribers.map { String(localized: "\(Formatting.compact($0)) subscribers") } ?? "",
            description: header["description"].text,
            thumbnail: banner,
            banner: true,
            // watchEndpoint in older client versions
            radioId: header["startRadioButton", "buttonRenderer", "navigationEndpoint"]
                .first("watchEndpoint", "watchPlaylistEndpoint")["playlistId"].string.flatMap { $0.isEmpty ? nil : $0 }
        ))
        // Signed out, YouTube says false whatever the account does.
        if subscription.exists, signedIn { artist.header.subscribed = subscription["subscribed"].bool ?? false }
        artist.header.channelId = subscription["channelId"].string
        artist.header.artistId = ownId

        var context = ItemContext(artists: [ArtistRef(id: ownId, name: name)], language: language)
        for wrapped in sectionList(in: response)["contents"].array {
            let list = wrapped["musicShelfRenderer"]
            if list.exists {
                artist.songs += tracks(list["contents"].array, context: context).filter { !$0.isEpisode }
                if artist.songsMore == nil, case .playlist(let playlist)? = route(list["bottomEndpoint"]) {
                    artist.songsMore = .playlist(playlist)
                    artist.header.shufflePlaylistId = playlist
                }
                continue
            }
            let carousel = wrapped["musicCarouselShelfRenderer"]
            let shelfHeader = carousel["header", "musicCarouselShelfBasicHeaderRenderer"]
            guard let title = shelfHeader["title"].text, !title.isEmpty else { continue }
            let more = route(shelfHeader["moreContentButton", "buttonRenderer", "navigationEndpoint"])
            context.albumType = switch more {
            case .browse(_, let params)? where params == singlesParams: .single
            case .browse(_, let params)? where params == albumsParams: .album
            default: AlbumType(label: title, language: language) ?? (YouTubeLocale.isSinglesShelf(title) ? .single : .album)
            }
            for item in carousel["contents"].array {
                switch Renderers.item(item, context: context) {
                // Episodes aren't top songs
                case .track(let track)? where !track.isEpisode:
                    artist.songs.append(track)
                case .card(let card)?:
                    switch card.kind {
                    case .album:
                        let type = releaseType(item["musicTwoRowItemRenderer"], language: context.language) ?? context.albumType
                        artist.releases.append(ArtistRelease(card: card, type: type))
                        if context.albumType == .single || context.albumType == .ep {
                            artist.singlesMore = artist.singlesMore ?? more
                        } else {
                            artist.albumsMore = artist.albumsMore ?? more
                        }
                    case .song:
                        // Music videos follow the top songs in one list.
                        if let track = card.track, !track.isEpisode { artist.songs.append(track) }
                    case .playlist, .podcast: artist.playlists.append(card)
                    case .artist: artist.related.append(card)
                    case .genre: break
                    }
                case .track?, nil:
                    break
                }
            }
        }
        return artist
    }

    static func artistThumbnail(_ response: JSON, id: String) -> (id: String, thumbnail: String?) {
        let header = response["header"].first("musicImmersiveHeaderRenderer", "musicVisualHeaderRenderer")
        let ownId = artistOwnId(in: header, fallback: id)
        // Visual headers carry a dedicated square avatar ahead of the banner
        let foreground = header["foregroundThumbnail"]
            .first("musicThumbnailRenderer", "croppedSquareThumbnailRenderer")["thumbnail", "thumbnails"]
        let raw = Thumbnail.bestURL(in: foreground, edge: Thumbnail.card)
            ?? Thumbnail.bestURL(in: Thumbnail.list(in: header), edge: Thumbnail.card)
        return (ownId, raw.flatMap { Thumbnail.allowedPortrait($0) })
    }

    private static func artistOwnId(in header: JSON, fallback: String) -> String {
        header["shareEndpoint", "shareEntityEndpoint", "serializedShareEntity"].string
            .flatMap(sharedChannelId) ?? fallback
    }

    static func release(_ wrapped: JSON, context: ItemContext) -> ArtistRelease? {
        guard case .card(let card)? = item(wrapped, context: context), card.kind == .album else { return nil }
        return ArtistRelease(card: card, type: releaseType(wrapped["musicTwoRowItemRenderer"], language: context.language) ?? context.albumType)
    }

    private static func releaseType(_ tile: JSON, language: String) -> AlbumType? {
        segments(tile["subtitle"].runs).lazy.compactMap { AlbumType(label: text($0), language: language) }.first
    }

    /// Field 3 of the base64 protobuf: the artist's own ID when the page was asked for by an alias.
    static func sharedChannelId(_ serialized: String) -> String? {
        guard let data = serialized.removingPercentEncoding.flatMap(Data.init(base64URLEncoded:)) else { return nil }
        var bytes = data[...]
        while let key = varint(&bytes) {
            let length: UInt64
            switch key & 7 {
            case 0:
                guard varint(&bytes) != nil else { return nil }
                continue
            case 1: length = 8
            case 2:
                guard let n = varint(&bytes) else { return nil }
                length = n
            case 5: length = 4
            default: return nil
            }
            guard length <= UInt64(bytes.count) else { return nil }
            let value = bytes.prefix(Int(length))
            if key >> 3 == 3, key & 7 == 2 { return String(bytes: value, encoding: .utf8) }
            bytes = bytes.dropFirst(Int(length))
        }
        return nil
    }

    private static func varint(_ bytes: inout Data.SubSequence) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while let byte = bytes.popFirst(), shift < 64 {
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }
}
