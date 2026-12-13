import Foundation

/// The parsers every page shares. Each returns nil for an item it can't read, so an odd item is skipped and never
/// fails the page.
enum Renderers {
    enum Item {
        case track(Track)
        case card(Card)
    }

    /// The parsed item in a `{"<kind>Renderer": {...}}` wrapper.
    static func item(_ wrapped: JSON, context: ItemContext = ItemContext()) -> Item? {
        guard let (key, renderer) = wrapped.onlyValue else { return nil }
        switch key {
        case "musicResponsiveListItemRenderer":
            if let track = track(renderer, context: context) { return .track(track) }
            return listCard(renderer, context: context).map(Item.card)
        case "musicTwoRowItemRenderer":
            return twoRowCard(renderer, context: context).map(Item.card)
        case "musicNavigationButtonRenderer":
            return genreCard(renderer).map(Item.card)
        case "musicMultiRowListItemRenderer":
            return episode(renderer, language: context.language).map(Item.track)
        default:
            return nil
        }
    }

    static func tracks(_ items: [JSON], context: ItemContext = ItemContext()) -> [Track] {
        items.compactMap { wrapped in
            guard case .track(let track)? = item(wrapped, context: context) else { return nil }
            return track
        }
    }

    static func cards(_ items: [JSON], context: ItemContext = ItemContext()) -> [Card] {
        items.compactMap { wrapped in
            guard case .card(let card)? = item(wrapped, context: context) else { return nil }
            return card
        }
    }
}

/// What the page around an item knows that the item itself leaves out.
struct ItemContext: Sendable {
    /// Album pages: the album every track is on.
    var album: AlbumRef?
    /// Album and artist pages: who the items are by when they don't say.
    var artists: [ArtistRef] = []
    /// The kind an unlabelled album tile is, as on an artist's singles shelf.
    var albumType: AlbumType = .album
    var subtitles: CardSubtitles = .composed
    /// Home: only official music videos count as videos, as uploads have no song version to look up.
    var musicVideosOnly = false
    var entries = false
    var language: String = InnerTube.english
}

enum CardSubtitles: Sendable {
    /// "Album • Artist • 2024", "Playlist • Channel", "1.2M subscribers".
    case composed
    /// As YouTube words it, as on Home.
    case asShown
}

enum AlbumType: Sendable {
    case album, ep, single, audiobook, show

    init?(label: String, language: String) {
        guard let type = YouTubeLocale.albumType(for: label, language: language) else { return nil }
        self = type
    }

    /// Phone's language, saved copies keep theirs
    var label: String {
        switch self {
        case .album: String(localized: "Album")
        case .ep: String(localized: "EP")
        case .single: String(localized: "Single")
        case .audiobook: String(localized: "Audiobook")
        case .show: String(localized: "Podcast")
        }
    }
}

// MARK: - Endpoints

extension Renderers {
    enum PageKind {
        case album, artist, playlist, podcast

        init?(pageType: String?) {
            switch pageType {
            case "MUSIC_PAGE_TYPE_ALBUM", "MUSIC_PAGE_TYPE_AUDIOBOOK": self = .album
            case "MUSIC_PAGE_TYPE_ARTIST", "MUSIC_PAGE_TYPE_AUDIOBOOK_ARTIST", "MUSIC_PAGE_TYPE_USER_CHANNEL",
                 "WEB_PAGE_TYPE_CHANNEL": self = .artist
            case "MUSIC_PAGE_TYPE_PLAYLIST", "WEB_PAGE_TYPE_PLAYLIST": self = .playlist
            case "MUSIC_PAGE_TYPE_PODCAST_SHOW_DETAIL_PAGE": self = .podcast
            default: return nil
            }
        }
    }

    static let libraryArtistPrefix = "MPLA"

    /// Playlists lose `VL`, shows lose `MPSP` to leave their episodes' playlist, library artists `MPLA` to open their own page
    static func page(_ endpoint: JSON) -> (kind: PageKind, id: String)? {
        let browse = endpoint["browseEndpoint"]
        guard let id = browse["browseId"].string, !id.isEmpty,
              // An uploaded or library artist whatever its page type, as their shelves would otherwise drop them
              let kind = id.hasPrefix(uploadedArtistPrefix) || id.hasPrefix(libraryArtistPrefix)
                  ? PageKind.artist
                  : PageKind(pageType: browse["browseEndpointContextSupportedConfigs", "browseEndpointContextMusicConfig", "pageType"].string)
        else { return nil }
        switch kind {
        case .playlist: return (kind, playlistId(id))
        case .podcast: return id.hasPrefix(showPrefix) ? (kind, String(id.dropFirst(showPrefix.count))) : nil
        case .artist where id.hasPrefix(libraryArtistPrefix): return (kind, String(id.dropFirst(libraryArtistPrefix.count)))
        case .album, .artist: return (kind, id)
        }
    }

    static func playlistId(_ browseId: String) -> String {
        browseId.hasPrefix("VL") ? String(browseId.dropFirst(2)) : browseId
    }

    /// The page a navigation endpoint opens, or nil for one that plays.
    static func route(_ endpoint: JSON) -> Route? {
        if let query = endpoint["searchEndpoint", "query"].string { return .search(query) }
        let browse = endpoint["browseEndpoint"]
        guard let id = browse["browseId"].string, !id.isEmpty else { return nil }
        let params = browse["params"].string.flatMap { $0.isEmpty ? nil : $0 }
        switch page(endpoint) {
        case (.album, let id)?: return .album(id)
        case (.artist, let id)?: return .artist(id)
        case (.playlist, let id)?: return .playlist(id)
        case (.podcast, let id)?: return .podcast(id)
        case nil: break
        }
        switch id {
        case "FEmusic_home": return .home
        case "FEmusic_explore": return .explore
        case "FEmusic_library_landing": return .library
        case "FEmusic_history": return .history
        case "FEmusic_new_releases": return .newReleases
        case "FEmusic_charts": return .charts
        case "FEmusic_moods_and_genres": return .moodsAndGenres
        case "FEmusic_moods_and_genres_category": return params.map(Route.genre)
        case "FEmusic_liked_playlists": return .libraryPlaylists
        case "FEmusic_liked_albums": return .libraryAlbums
        case "FEmusic_library_corpus_track_artists", "FEmusic_library_corpus_artists": return .libraryArtists
        case "FEmusic_liked_videos": return .librarySongs
        case "FEmusic_library_non_music_audio_list": return .libraryPodcasts
        default: break
        }
        if id.hasPrefix("VL") { return .playlist(playlistId(id)) }
        if id.hasPrefix("MPRE") { return .album(id) }
        if id.hasPrefix("UC") { return .artist(id) }
        return .browse(id: id, params: params)
    }

    /// Nil when missing, except on Home, which counts only OMV
    static func isVideo(type: String?, context: ItemContext = ItemContext()) -> Bool? {
        if context.musicVideosOnly { return type == "MUSIC_VIDEO_TYPE_OMV" }
        return type.map { $0 != "MUSIC_VIDEO_TYPE_ATV" && $0 != episodeType && $0 != uploadType }
    }

    static func musicVideoType(_ watchEndpoint: JSON) -> String? {
        watchEndpoint["watchEndpointMusicSupportedConfigs", "watchEndpointMusicConfig", "musicVideoType"].string
    }

    static func token(_ continuationEndpoint: JSON) -> String? {
        if let direct = continuationEndpoint["continuationCommand", "token"].string, !direct.isEmpty {
            return direct
        }
        for command in continuationEndpoint["commandExecutorCommand", "commands"].elements {
            if let nested = command["continuationCommand", "token"].string, !nested.isEmpty {
                return nested
            }
        }
        return nil
    }
}

// MARK: - Runs

extension Renderers {
    static func segments(_ runs: [JSON]) -> [[JSON]] {
        var segments: [[JSON]] = []
        var current: [JSON] = []
        for run in runs {
            if run["text"].string == " • " {
                if !current.isEmpty { segments.append(current) }
                current = []
            } else {
                current.append(run)
            }
        }
        if !current.isEmpty { segments.append(current) }
        return segments
    }

    static func text(_ runs: [JSON]) -> String {
        if runs.isEmpty { return "" }
        if runs.count == 1 { return runs[0]["text"].string ?? "" }
        var out = ""
        for run in runs {
            if let t = run["text"].string { out += t }
        }
        return out
    }

    static func linkedArtists(_ runs: [JSON]) -> [ArtistRef] {
        runs.compactMap { run in
            let browse = run["navigationEndpoint", "browseEndpoint"]
            guard let id = browse["browseId"].string, let name = run["text"].string else { return nil }
            // Without a page type, a `UC` ID is a channel.
            let kind = PageKind(pageType: browse["browseEndpointContextSupportedConfigs", "browseEndpointContextMusicConfig", "pageType"].string)
            return kind == .artist || (kind == nil && id.hasPrefix("UC")) ? ArtistRef(id: id, name: name) : nil
        }
    }

    static func unlinkedArtists(in segment: [JSON]) -> [ArtistRef] {
        segment.enumerated().compactMap { index, run in
            guard let name = run["text"].string, index.isMultiple(of: 2), !YouTubeLocale.isVariousArtists(name) else { return nil }
            return ArtistRef(id: nil, name: name)
        }
    }

    static func unlinkedArtists(_ segments: [[JSON]], language: String) -> [ArtistRef] {
        guard let segment = segments.first(where: { !YouTubeLocale.isTypeLabel(text($0), language: language) }) else { return [] }
        return unlinkedArtists(in: segment)
    }

    static func album(_ runs: [JSON]) -> AlbumRef? {
        runs.lazy.compactMap { run -> AlbumRef? in
            guard let name = run["text"].string, case (.album, let id)? = page(run["navigationEndpoint"]) else { return nil }
            return AlbumRef(id: id, name: name)
        }.first
    }

    static func pageType(_ endpoint: JSON) -> String? {
        endpoint["browseEndpoint", "browseEndpointContextSupportedConfigs", "browseEndpointContextMusicConfig", "pageType"].string
    }
}
