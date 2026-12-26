import Foundation

public enum CardKind: String, Codable, Hashable, Sendable {
    case album, playlist, artist, genre
    /// A single song, played with a radio after it.
    case song
    /// A show, by its playlist ID
    case podcast
}

public struct Card: Codable, Hashable, Sendable, Identifiable {
    public var kind: CardKind
    /// Browse ID of an album or artist, playlist ID, genre params, or the video ID of a song.
    public var id: String
    public var title: String
    public var subtitle: String
    public var thumbnail: String?
    /// Genre chips carry YouTube's colour for them, as 0xRRGGBB.
    public var color: UInt32?
    /// The song a song card plays.
    public var track: Track?

    public init(
        kind: CardKind, id: String, title: String, subtitle: String = "",
        thumbnail: String? = nil, color: UInt32? = nil, track: Track? = nil
    ) {
        self.kind = kind
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.thumbnail = thumbnail
        self.color = color
        self.track = track
    }

    public init(song track: Track) {
        self.init(
            kind: .song, id: track.id, title: track.title, subtitle: track.artistNames,
            thumbnail: track.thumbnail.map { Thumbnail.resized($0, edge: Thumbnail.card) }, track: track.unrated
        )
    }

    /// A playlist just made, its count worded as `Formatting.recountSongs` reads it back
    public init(newPlaylist id: String, title: String, songs count: Int, thumbnail: String? = nil) {
        let subtitle = "\(String(localized: "Playlist")) • \(Formatting.songs(count))"
        self.init(kind: .playlist, id: id, title: title, subtitle: subtitle, thumbnail: thumbnail)
    }

    /// A pinnable page as a card, nil for others or without a title
    public init?(pinning route: Route, _ header: PageHeader) {
        guard let (kind, id) = route.cardID, !header.title.isEmpty else { return nil }
        // A banner stays wide, as the image pipeline asks for it in its own shape.
        let art = header.banner ? header.thumbnail : header.thumbnail.map { Thumbnail.resized($0, edge: Thumbnail.card) }
        // The artist's own ID should the route be an alias
        let own = kind == .artist ? header.artistId ?? id : id
        self.init(kind: kind, id: own, title: header.title, subtitle: header.subtitle, thumbnail: art)
    }

    /// An artist's card as the artist, for blocking.
    public var artist: ArtistRef? {
        // An uploaded artist is the account's own tags, no one to block
        kind == .artist && !isUpload ? ArtistRef(id: id, name: title) : nil
    }

    /// The same song, album, playlist or artist, whichever page's card it is.
    public func matches(_ other: Card) -> Bool {
        kind == other.kind && id == other.id
    }

    /// The page the card opens, if it opens one rather than playing.
    public var route: Route? {
        switch kind {
        case .album: .album(id)
        case .playlist: .playlist(id)
        case .artist: .artist(id)
        case .genre: .genre(id)
        case .podcast: .podcast(id)
        case .song: nil
        }
    }
}

/// One of the user's playlists, offered by "Save to playlist".
public struct PlaylistOption: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    /// The song is in it already.
    public var contains: Bool

    public init(id: String, title: String, contains: Bool = false) {
        self.id = id
        self.title = title
        self.contains = contains
    }
}
