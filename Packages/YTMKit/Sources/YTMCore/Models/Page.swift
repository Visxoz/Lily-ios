import Foundation

/// How tapping one track of a section fills the queue.
public enum QueueMode: String, Codable, Hashable, Sendable {
    /// Queue the whole section from the tapped track.
    case section
    /// Play the track, then a radio based on it.
    case radio
}

public enum CardLayout: String, Codable, Hashable, Sendable {
    case carousel, grid, chips, chipRows
    /// One large card for the best search match.
    case top
    /// YouTube Music's Speed dial: pages of three by three tiles.
    case speedDial
}

public struct TrackSection: Codable, Hashable, Sendable {
    public var title: String
    public var tracks: [Track]
    public var mode: QueueMode
    /// Album pages show track numbers instead of artwork.
    public var numbered: Bool
    public var more: Route?

    public init(title: String, tracks: [Track], mode: QueueMode, numbered: Bool = false, more: Route? = nil) {
        self.title = title
        self.tracks = tracks
        self.mode = mode
        self.numbered = numbered
        self.more = more
    }
}

public struct CardSection: Codable, Hashable, Sendable {
    public var title: String
    public var cards: [Card]
    public var layout: CardLayout
    public var more: Route?

    public init(title: String, cards: [Card], layout: CardLayout, more: Route? = nil) {
        self.title = title
        self.cards = cards
        self.layout = layout
        self.more = more
    }
}

public enum Section: Codable, Hashable, Sendable {
    case tracks(TrackSection)
    case cards(CardSection)

    public var title: String {
        switch self {
        case .tracks(let s): s.title
        case .cards(let s): s.title
        }
    }

    public var more: Route? {
        switch self {
        case .tracks(let s): s.more
        case .cards(let s): s.more
        }
    }

    public var isEmpty: Bool {
        switch self {
        case .tracks(let s): s.tracks.isEmpty
        case .cards(let s): s.cards.isEmpty
        }
    }

    public var itemCount: Int {
        switch self {
        case .tracks(let s): s.tracks.count
        case .cards(let s): s.cards.count
        }
    }

    /// Empty sections are not worth a row.
    public static func tracks(_ title: String, _ tracks: [Track], mode: QueueMode, numbered: Bool = false, more: Route? = nil) -> Section? {
        tracks.isEmpty ? nil : .tracks(TrackSection(title: title, tracks: tracks, mode: mode, numbered: numbered, more: more))
    }

    public static func cards(_ title: String, _ cards: [Card], layout: CardLayout, more: Route? = nil) -> Section? {
        cards.isEmpty ? nil : .cards(CardSection(title: title, cards: cards, layout: layout, more: more))
    }
}

public struct PageHeader: Codable, Hashable, Sendable {
    /// "Album", "Single", "Playlist", "Artist"…, shown above the title.
    public var label: String
    public var title: String
    public var subtitle: String
    /// Counts and lengths: "12 songs • 43 min".
    public var meta: String
    public var description: String?
    public var thumbnail: String?
    /// Artists show a wide image behind the title.
    public var banner: Bool
    /// Playlist whose tracks Shuffle loads when the page's are incomplete.
    public var shufflePlaylistId: String?
    public var radioId: String?
    /// The playlist holding the page's songs, whose rest Play and Shuffle load when the page's are unfinished.
    public var playlistId: String?
    // Optional, as are those below, so a page saved before they were read still decodes.
    /// A playlist's song count, counting those not loaded.
    public var count: Int?
    /// True for one of the account's own playlists, which it can edit.
    public var editable: Bool?
    /// Who can see the account's own playlist.
    public var privacy: PlaylistPrivacy?
    /// Whether the album or playlist is in the library, saved by `playlistId`; unknown signed out and on the
    /// account's own playlists.
    public var saved: Bool?
    /// Whether the account is subscribed to the artist; unknown signed out.
    public var subscribed: Bool?
    /// The channel subscribing to the artist takes.
    public var channelId: String?
    /// The artist's own ID, which its songs name; the route's may be an alias of it.
    public var artistId: String?

    public init(
        label: String = "", title: String, subtitle: String = "", meta: String = "",
        description: String? = nil, thumbnail: String? = nil,
        banner: Bool = false, shufflePlaylistId: String? = nil, radioId: String? = nil,
        playlistId: String? = nil
    ) {
        self.label = label
        self.title = title
        self.subtitle = subtitle
        self.meta = meta
        self.description = description
        self.thumbnail = thumbnail
        self.banner = banner
        self.shufflePlaylistId = shufflePlaylistId
        self.radioId = radioId
        self.playlistId = playlistId
    }
}

/// What a page still has to fetch after it shows; `YTMusic.loadMore` fetches one step of it at a time.
public enum Continuation: Codable, Hashable, Sendable {
    /// The rest of a long playlist, `seen` entry IDs drop repeats, `fetched` (repeats included) counts against
    /// `YTMusic.cap(for:)`, and `followed` tokens end a list whose tokens loop.
    case tracks(token: String, seen: Set<String> = [], fetched: Int = 0, followed: Set<String> = [])
    /// The Home feed's further shelves, with those read but held back until the ones above them in
    /// `HomeFeed.shelfOrder` arrive.
    case shelves(token: String, pagesLeft: Int, held: [Section])
    /// The shelves below Songs on All, the filter chips can load them first
    case searchShelves(query: String)
    /// The rest of one kind of search result.
    case search(token: String, stepsLeft: Int)
    /// A mood chip's further Home pages, each shelf showing as it comes.
    case moodShelves(token: String, pagesLeft: Int)
}

/// A Home mood chip, its label and the params its feed is browsed with.
public struct HomeChip: Codable, Hashable, Sendable {
    public var title: String
    public var params: String

    public init(title: String, params: String) {
        self.title = title
        self.params = params
    }

    /// The pill picked over `mood`'s feed, All for Home's or a chip no longer listed, so the pills stay to go back with.
    public static func picked(_ mood: String?, in chips: [HomeChip]) -> Int {
        chips.firstIndex { $0.params == mood }.map { $0 + 1 } ?? 0
    }

    /// The mood pill `index` leads to from `mood`, nil being Home's own feed, a chip picked again goes back to Home.
    public static func mood(picking index: Int, from mood: String?, in chips: [HomeChip]) -> String? {
        guard index != 0 else { return nil }
        guard index > 0, index <= chips.count else { return mood }
        let params = chips[index - 1].params
        return params == mood ? nil : params
    }
}

public struct Page: Codable, Hashable, Sendable {
    public var header: PageHeader?
    public var sections: [Section]
    public var more: Continuation?
    /// Signed-in Home's mood chips, optional so a Home saved before them still decodes.
    public var chips: [HomeChip]?

    public init(header: PageHeader? = nil, sections: [Section], more: Continuation? = nil, chips: [HomeChip]? = nil) {
        self.header = header
        self.sections = sections
        self.more = more
        self.chips = chips
    }

    /// What the header's Play and Shuffle buttons queue: the page's track list, which comes first.
    public var headerTracks: [Track] {
        guard header != nil, case .tracks(let s)? = sections.first else { return [] }
        return s.tracks
    }
}

public enum Route: Codable, Hashable, Sendable {
    case home, explore, library, history
    /// Signed-in Home through one mood chip, by its browse params.
    case homeMood(String)
    /// Every kind's top results, or one kind's full list.
    case search(String, SearchKind? = nil)
    case album(String)
    case playlist(String)
    case artist(String)
    /// A show, by its playlist ID
    case podcast(String)
    /// A mood or genre, by its browse params.
    case genre(String)
    case libraryPlaylists, libraryAlbums, libraryArtists, librarySongs
    /// The account's uploads
    case libraryUploads, libraryUploadedAlbums, libraryUploadedArtists
    case libraryPodcasts
    /// "More" on an artist's discography or a Home shelf.
    case browse(id: String, params: String?)
    case newReleases, charts, moodsAndGenres
    /// The songs, albums and playlists kept on the phone, which the app lists itself.
    case downloads
    /// Listening stats kept on the phone
    case replay
    /// Built on the phone from followed and most played artists
    case releaseRadar
    /// The user's own files, which play in place of YouTube's streams
    case yourFiles
    /// One of Library's playlist folders, kept on the phone
    case folder(UUID)
    /// A playlist made signed out, kept on the phone
    case localPlaylist(UUID)

    public static let likedSongs = Route.playlist(BuiltInPlaylist.likedMusic)

    /// One ID that opens a different list for each account
    public var isPerAccount: Bool {
        self == .likedSongs || self == .playlist(BuiltInPlaylist.episodesForLater) || self == .playlist(BuiltInPlaylist.newEpisodes)
    }

    /// Home itself or one of its mood chips.
    public var isHome: Bool {
        if case .homeMood = self { true } else { self == .home }
    }

    /// A pinnable page's kind and ID for its card
    var cardID: (kind: CardKind, id: String)? {
        switch self {
        case .album(let id): (.album, id)
        case .playlist(let id): (.playlist, id)
        case .artist(let id): (.artist, id)
        case .podcast(let id): (.podcast, id)
        default: nil
        }
    }

    /// An uploaded album's or artist's page
    public var isUpload: Bool {
        switch self {
        case .album(let id), .artist(let id): Renderers.isUploadPage(id)
        default: false
        }
    }

    /// What deleting an uploaded album takes, its browse ID without the prefix as ytmusicapi's `delete_upload_entity`
    public var uploadEntity: String? {
        guard case .album(let id) = self, id.hasPrefix(Renderers.uploadedAlbumPrefix) else { return nil }
        return String(id.dropFirst(Renderers.uploadedAlbumPrefix.count))
    }
}

enum BuiltInPlaylist {
    /// Liked music, an auto playlist.
    static let likedMusic = "LM"
    /// The "Shuffle all" row.
    static let shuffleAll = "MLCT"
    static let episodesForLater = "SE"
    /// New episodes from the account's shows, an auto playlist
    static let newEpisodes = "RDPN"
    static let skippedInLists: Set = [likedMusic, shuffleAll]
}
