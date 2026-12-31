import Foundation

// Models are Sendable to cross actors, and those saved as is (session, history, the cached Home feed) are Codable.

public struct ArtistRef: Codable, Hashable, Sendable {
    public var id: String?
    public var name: String

    public init(id: String?, name: String) {
        self.id = id
        self.name = name
    }
}

public struct AlbumRef: Codable, Hashable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct Track: Codable, Hashable, Sendable, Identifiable {
    /// The video ID.
    public var id: String
    public var title: String
    public var artists: [ArtistRef]
    public var album: AlbumRef?
    /// Length in seconds, when YouTube said.
    public var duration: Int?
    public var thumbnail: String?
    public var trackNumber: Int?
    /// A music video, which may have an audio-only song version YouTube Music plays instead.
    public var isVideo: Bool
    /// The entry's own ID in the account's playlist it was read from, which removing or moving it takes. Never
    /// saved, as it means nothing away from that playlist's page.
    public var setVideoId: String?
    /// On history rows alone, never saved
    public var historyToken: String?
    /// On an upload's rows alone, what deleting it takes, never saved
    public var uploadEntity: String?
    /// Saved only when true, so older files decode
    private var upload: Bool?
    /// An episode's date and rounded length in YouTube's words, maybe empty, nil for songs
    var episode: String?
    /// An episode's show by its playlist ID, saved only when known so older files decode
    public var showId: String?
    /// The E badge, saved only when true like upload
    private var explicit: Bool?
    /// An episode's day, which a show's sort goes by, saved only when known
    var published: Date?
    /// The account's rating as its list said, saved only when set, this session's ratings beat it
    private var rated: Rating?

    private enum CodingKeys: String, CodingKey {
        case id, title, artists, album, duration, thumbnail, trackNumber, isVideo, upload, episode, showId, explicit, published, rated
    }

    public init(
        id: String, title: String, artists: [ArtistRef] = [], album: AlbumRef? = nil,
        duration: Int? = nil, thumbnail: String? = nil, trackNumber: Int? = nil,
        isVideo: Bool = false, isUpload: Bool = false, isExplicit: Bool = false, episode: String? = nil, showId: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artists = artists
        self.album = album
        self.duration = duration
        self.thumbnail = thumbnail
        self.trackNumber = trackNumber
        self.isVideo = isVideo
        upload = isUpload ? true : nil
        explicit = isExplicit ? true : nil
        self.episode = episode
        self.showId = showId
    }

    /// The account's own upload, private and without radio
    public var isUpload: Bool { upload == true }

    public var isExplicit: Bool { explicit == true }

    public var rating: Rating {
        get { rated ?? Rating.none }
        set { rated = newValue == .none ? nil : newValue }
    }

    /// For files that outlive the rating, or the account it's from
    public var unrated: Track {
        var track = self
        track.rated = nil
        return track
    }

    /// Never scrobbled, counted in Replay or seeding a radio
    public var isEpisode: Bool { episode != nil }

    public var seedsRadio: Bool { !isUpload && !isEpisode }

    public var artistNames: String { ArtistRef.joined(artists) }

    /// A row's second line, an episode's date then show
    public var byline: String {
        guard let episode, !episode.isEmpty else { return artistNames }
        return artists.isEmpty ? episode : "\(episode) • \(artistNames)"
    }

    public var firstArtistId: String? { artists.lazy.compactMap(\.id).first }
    /// Each credited artist with a page, once
    public var linkedArtists: [ArtistRef] {
        var seen = Set<String>()
        return artists.filter { $0.id.map { seen.insert($0).inserted } ?? false }
    }
    /// A song may be on one its row didn't name, videos, uploads and episodes only on one they name
    public var mayHaveAlbum: Bool { album != nil || !(isVideo || isUpload || isEpisode) }
    public var seconds: Double { Double(duration ?? 0) }

    /// Quick with none to match, the usual case, as this runs over whole queues and batches.
    public func isBy(anyOf artists: [ArtistRef]) -> Bool {
        !artists.isEmpty && self.artists.contains { mine in artists.contains(where: mine.matches) }
    }
}

extension ArtistRef {
    public static func joined(_ artists: [ArtistRef]) -> String {
        if artists.isEmpty { return "" }
        if artists.count == 1 { return artists[0].name }
        return artists.lazy.map(\.name).joined(separator: ", ")
    }

    /// The same artist by ID or by name, as some rows carry no ID and others an alias or a video uploader's channel.
    public func matches(_ other: ArtistRef) -> Bool {
        if let id, id == other.id { return true }
        if name == other.name { return true }
        let a = name.utf8
        let b = other.name.utf8
        if a.count != b.count {
            if a.allSatisfy({ $0 < 0x80 }), b.allSatisfy({ $0 < 0x80 }) { return false }
            return name.caseInsensitiveCompare(other.name) == .orderedSame
        }
        var ia = a.startIndex
        var ib = b.startIndex
        while ia < a.endIndex {
            var ca = a[ia]
            var cb = b[ib]
            if ca >= 0x80 || cb >= 0x80 {
                return name.caseInsensitiveCompare(other.name) == .orderedSame
            }
            if ca >= 65, ca <= 90 { ca |= 0x20 }
            if cb >= 65, cb <= 90 { cb |= 0x20 }
            if ca != cb { return false }
            a.formIndex(after: &ia)
            b.formIndex(after: &ib)
        }
        return true
    }
}

extension [Track] {
    /// Counts as episodes and starts no radio
    var areEpisodes: Bool { !isEmpty && allSatisfy(\.isEpisode) }

    /// Without `blocked` artists' songs; the same array, uncopied, with none blocked.
    public func leavingOut(_ blocked: Blocked) -> [Track] {
        blocked.isEmpty ? self : filter { !blocked.has($0) }
    }

    /// Leaves out `blocked` artists' songs but the one at `sparing`, answering its new index.
    public func removingSongs(by blocked: Blocked, sparing: Int?) -> (tracks: [Track], index: Int?) {
        guard !blocked.isEmpty else { return (self, sparing) }
        var kept: [Track] = []
        var index: Int?
        for (at, track) in enumerated() where at == sparing || !blocked.has(track) {
            if at == sparing { index = kept.count }
            kept.append(track)
        }
        return (kept, index)
    }
}

public enum Rating: String, Codable, Hashable, Sendable {
    case none = "INDIFFERENT"
    case like = "LIKE"
    case dislike = "DISLIKE"
}
