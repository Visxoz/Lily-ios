import Foundation

extension Renderers {
    /// A `musicTwoRowItemRenderer`'s body: a page tile, or a song tile that plays.
    static func twoRowCard(_ renderer: JSON, context: ItemContext = ItemContext()) -> Card? {
        guard let title = renderer["title"].text, !title.isEmpty else { return nil }
        let subtitle = renderer["subtitle"].runs
        let thumbnails = Thumbnail.list(in: renderer)
        let endpoint = renderer["navigationEndpoint"]
        let watch = endpoint["watchEndpoint"]
        if let videoId = watch["videoId"].string, !videoId.isEmpty {
            // Genre radios ("Pop radio") have no page or song of their own.
            if watch["playlistId"].string?.hasPrefix("RDQM") == true { return nil }
            let type = musicVideoType(watch)
            let track = Track(
                id: videoId, title: title, artists: artists(subtitle, type: type, language: context.language, else: segments(subtitle)),
                thumbnail: Thumbnail.pick(thumbnails, edge: Thumbnail.row),
                isVideo: isVideo(type: type, context: context) ?? false, isUpload: type == uploadType,
                isExplicit: isExplicit(renderer["subtitleBadges"].elements),
                episode: type == episodeType ? "" : nil, showId: type == episodeType ? showId(subtitle) : nil
            )
            return Card(
                kind: .song, id: videoId, title: title, subtitle: text(subtitle),
                thumbnail: Thumbnail.pick(thumbnails, edge: Thumbnail.card), track: track
            )
        }
        if let playlistId = endpoint["watchPlaylistEndpoint", "playlistId"].string, !playlistId.isEmpty {
            return Card(
                kind: .playlist, id: playlistId, title: title,
                subtitle: subtitleText(.playlist, subtitle, context: context),
                thumbnail: Thumbnail.pick(thumbnails, edge: Thumbnail.card)
            )
        }
        return pageCard(endpoint, title: title, subtitle: subtitle, thumbnails: thumbnails, context: context)
    }

    /// A `musicResponsiveListItemRenderer`'s body as an album, artist or playlist card.
    static func listCard(_ renderer: JSON, context: ItemContext = ItemContext()) -> Card? {
        let columns = renderer["flexColumns"].elements
        guard !columns.isEmpty, let title = columnText(columns[0]).text, !title.isEmpty else { return nil }
        let endpoint = renderer["navigationEndpoint"]
        if case (.playlist, let id)? = page(endpoint), BuiltInPlaylist.skippedInLists.contains(id) { return nil }
        let subtitle = columns.count > 1 ? columnText(columns[1]).runs : []
        return pageCard(endpoint, title: title, subtitle: subtitle, thumbnails: Thumbnail.list(in: renderer), context: context)
    }

    static func topResultCard(_ renderer: JSON, context: ItemContext = ItemContext()) -> Card? {
        guard let title = renderer["title"].text, !title.isEmpty else { return nil }
        return pageCard(
            renderer["onTap"], title: title, subtitle: renderer["subtitle"].runs,
            thumbnails: Thumbnail.list(in: renderer), context: context
        )
    }

    /// A mood or genre chip from a `musicNavigationButtonRenderer`'s body; other navigation buttons (New releases,
    /// Charts) are not genres.
    static func genreCard(_ renderer: JSON) -> Card? {
        let browse = renderer["clickCommand", "browseEndpoint"]
        guard browse["browseId"].string == "FEmusic_moods_and_genres_category",
              let params = browse["params"].string, !params.isEmpty,
              let title = renderer["buttonText"].text, !title.isEmpty
        else { return nil }
        // ARGB: the alpha is always opaque, and the model holds RGB.
        let color = renderer["solid", "leftStripeColor"].int.map { UInt32(truncatingIfNeeded: $0) & 0xFF_FFFF }
        return Card(kind: .genre, id: params, title: title, color: color)
    }

    private static func pageCard(
        _ endpoint: JSON, title: String, subtitle: [JSON], thumbnails: JSON, context: ItemContext
    ) -> Card? {
        guard let (page, id) = page(endpoint) else { return nil }
        let kind: CardKind = switch page {
        case .album: .album
        case .artist: .artist
        case .playlist: .playlist
        case .podcast: .podcast
        }
        return Card(
            kind: kind, id: id, title: title, subtitle: subtitleText(kind, subtitle, context: context),
            thumbnail: Thumbnail.pick(thumbnails, edge: Thumbnail.card)
        )
    }

    private static func subtitleText(_ kind: CardKind, _ runs: [JSON], context: ItemContext) -> String {
        guard context.subtitles == .composed else { return text(runs) }
        let segments = segments(runs).map { (runs: $0, text: text($0)) }
        switch kind {
        case .album:
            let type = segments.lazy.compactMap { AlbumType(label: $0.text, language: context.language) }.first ?? context.albumType
            let year = segments.lazy.compactMap { segment in Formatting.year(segment.text).map { (raw: segment.text, year: $0) } }.first
            var artists = linkedArtists(runs)
            if artists.isEmpty, let names = segments.first(where: {
                $0.text != year?.raw && AlbumType(label: $0.text, language: context.language) == nil
                    && !YouTubeLocale.isTypeLabel($0.text, language: context.language)
            }) {
                artists = unlinkedArtists(in: names.runs)
            }
            if artists.isEmpty { artists = context.artists }
            let names = ArtistRef.joined(artists)
            return [type.label, names.isEmpty ? nil : names, year.map { String($0.year) }].compactMap(\.self).joined(separator: " • ")
        case .artist:
            if let songs = songCount(segments.lazy.map(\.text)) { return Formatting.songs(songs) }
            let count = segments.lazy.compactMap { Formatting.count($0.text, language: context.language) }.first
            return count.map { String(localized: "\(Formatting.compact($0)) subscribers") } ?? String(localized: "Artist")
        case .playlist:
            let channel = linkedArtists(runs).first?.name
            let byYouTube = segments.contains { $0.text.hasPrefix("YouTube") }
            let songs = byYouTube ? songCount(segments.lazy.map(\.text)) : nil
            return [String(localized: "Playlist"), channel, songs.map(Formatting.songs)].compactMap(\.self).joined(separator: " • ")
        case .podcast:
            let author = segments.first { !YouTubeLocale.isTypeLabel($0.text, language: context.language) }?.text
            return [String(localized: "Podcast"), author].compactMap(\.self).joined(separator: " • ")
        case .genre, .song:
            return text(runs)
        }
    }

    private static func songCount(_ texts: some Collection<String>) -> Int? {
        texts.lazy.filter(YouTubeLocale.isSongCount).compactMap(Formatting.number).first
    }
}
