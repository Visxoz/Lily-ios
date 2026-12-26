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

public enum Rating: String, Codable, Hashable, Sendable {
    case none = "INDIFFERENT"
    case like = "LIKE"
    case dislike = "DISLIKE"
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

public struct Lyrics: Codable, Hashable, Sendable {
    /// A word or syllable as sung, its text keeping any space after it.
    public struct Word: Codable, Hashable, Sendable {
        public var text: String
        public var start: Double
        public var end: Double
    }

    /// Far past any song's, as a site's or uploader's can run to hundreds of thousands and the panel lays out them all
    static let maxLines = 5_000

    public var lines: [String]
    /// Each line's start in seconds when synced, else empty.
    public var starts: [Double]
    /// Each line's end where every line has one, else empty.
    public var ends: [Double]
    /// Each line's words when sung word by word, else empty; a line may still have none.
    public var words: [[Word]]
    /// Each line's translation, "" where it has none; empty without any.
    public var translations: [String]
    /// Each line in Latin letters, likewise.
    public var romanised: [String]
    /// A duet's second singer's lines, shown trailing
    public var trailing: IndexSet
    /// Each line's background vocals, not in its words, likewise
    public var background: [String]
    /// Their timed words, likewise
    public var backgroundWords: [[Word]]
    /// Where they come from, such as "Source: Musixmatch".
    public var source: String
    /// Lines with censored words filled in from another site, each holding its other form so the setting can swap back
    public var refills: [Int: String] = [:]
    /// Whether `lines` show the filled-in form of `refills`
    public var filled = false

    public init(
        lines: [String], starts: [Double] = [], ends: [Double] = [], words: [[Word]] = [], translations: [String] = [],
        romanised: [String] = [], trailing: IndexSet = [], background: [String] = [], backgroundWords: [[Word]] = [],
        source: String = ""
    ) {
        self.lines = lines
        self.starts = starts
        self.ends = ends
        self.words = words
        self.translations = translations
        self.romanised = romanised
        self.trailing = trailing
        self.background = background
        self.backgroundWords = backgroundWords
        self.source = source
    }

    /// Saves before 1.0.9 lack refills
    public init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        lines = try file.decode([String].self, forKey: .lines)
        guard lines.count <= Self.maxLines else {
            throw DecodingError.dataCorruptedError(forKey: .lines, in: file, debugDescription: "Too many lines")
        }
        starts = try file.decode([Double].self, forKey: .starts)
        ends = try file.decode([Double].self, forKey: .ends)
        words = try file.decode([[Word]].self, forKey: .words)
        translations = try file.decode([String].self, forKey: .translations)
        romanised = try file.decode([String].self, forKey: .romanised)
        trailing = try file.decode(IndexSet.self, forKey: .trailing)
        background = try file.decode([String].self, forKey: .background)
        backgroundWords = try file.decode([[Word]].self, forKey: .backgroundWords)
        source = try file.decode(String.self, forKey: .source)
        refills = try file.decodeIfPresent([Int: String].self, forKey: .refills) ?? [:]
        filled = try file.decodeIfPresent(Bool.self, forKey: .filled) ?? false
    }

    public var isSynced: Bool { !starts.isEmpty && starts.count == lines.count }
    public var isWordSynced: Bool { isSynced && words.count == lines.count }
    public var hasTranslations: Bool { !translations.isEmpty && translations.count == lines.count }
    public var isRomanised: Bool { !romanised.isEmpty && romanised.count == lines.count }
    public var hasBackground: Bool { !background.isEmpty && background.count == lines.count }
    public var isBackgroundWordSynced: Bool { isSynced && backgroundWords.count == lines.count }

    /// The line playing at `time`, for synced lyrics.
    public func lineIndex(at time: Double) -> Int? {
        guard isSynced else { return nil }
        // Binary search: the last start at or before `time`.
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo == 0 ? nil : lo - 1
    }

    /// A millisecond over, as offset arithmetic can round a line's start just short
    public func lineIndex(at time: Double, offset: Double) -> Int? {
        lineIndex(at: time - offset + 0.001)
    }

    /// Stands in for a line through a break in the singing
    public static let breakNote = "♪"

    /// The line to show on its own at `index`, from `translations` where they have it, a note through a break.
    /// Nil if untimed.
    public func peekLine(at index: Int?, translations: [String]) -> String? {
        guard isSynced else { return nil }
        guard let index, lines.indices.contains(index), !Self.isBreak(lines[index]) else { return Self.breakNote }
        let translation = translations.indices.contains(index) ? translations[index] : ""
        return translation.isEmpty ? lines[index] : translation
    }

    /// A blank or ♪ line, a break in the singing
    public static func isBreak(_ line: String) -> Bool {
        !line.unicodeScalars.contains { $0.properties.isAlphabetic || $0.properties.numericType != nil }
    }

    /// How long a line counts as sung at most, in seconds.
    private static let lineSeconds = 5.0
    /// Sung spans closer than this are one, as a breath isn't a gap.
    private static let sungGap = 0.6

    /// Where they are sung, sorted and merged: word timing where present, else each line to its end, at most
    /// `lineSeconds` and never past the next line. Nil if untimed.
    public var sung: [Range<Double>]? { sungDetail?.spans }

    /// Sung spans, paired with whether each one ends on a real word timestamp.
    public var sungDetail: (spans: [Range<Double>], exactEnds: [Bool])? {
        guard isSynced else { return nil }
        var spans: [(start: Double, end: Double, exact: Bool)] = []
        spans.reserveCapacity(lines.count)
        var sorted = true
        var previousStart = -Double.infinity
        // Checked before they become ranges, which trap on an end before the start.
        func add(_ start: Double, _ end: Double, exact: Bool) {
            guard start.isFinite, end.isFinite, start < end else { return }
            if start < previousStart { sorted = false }
            previousStart = start
            spans.append((start, end, exact))
        }
        for (i, line) in lines.enumerated() {
            // Background vocals are sung too, so no fade cuts them
            if backgroundWords.indices.contains(i) {
                for word in backgroundWords[i] { add(word.start, word.end, exact: true) }
            }
            if words.indices.contains(i), !words[i].isEmpty {
                let lineWords = words[i]
                for word in lineWords.dropLast() { add(word.start, word.end, exact: true) }
                let last = lineWords[lineWords.count - 1]
                // Only an open Enhanced LRC final word falls back to `lineEnd(i)` past a normal syllable.
                let openHeld = ends.isEmpty && last.end - last.start > 1.5 && last.end == lineEnd(i)
                add(last.start, last.end, exact: !openHeld)
                continue
            }
            // A break still ends the line before
            guard !Self.isBreak(line) else { continue }
            add(starts[i], lineEnd(i), exact: false)
        }
        guard !spans.isEmpty else { return nil }
        if !sorted { spans.sort { $0.start < $1.start } }
        let capacity = min(spans.count, lines.count)
        var merged: [Range<Double>] = []
        var exactEnds: [Bool] = []
        merged.reserveCapacity(capacity)
        exactEnds.reserveCapacity(capacity)
        for (start, end, exact) in spans {
            if let last = merged.last, start - last.upperBound < Self.sungGap {
                if end > last.upperBound {
                    merged[merged.count - 1] = last.lowerBound..<end
                    exactEnds[exactEnds.count - 1] = exact
                } else if end == last.upperBound, exact {
                    exactEnds[exactEnds.count - 1] = true
                }
            } else {
                merged.append(start..<end)
                exactEnds.append(exact)
            }
        }
        return (merged, exactEnds)
    }

    /// Where synced line `i` stops: its end, at most `lineSeconds` and never past the next line
    public func lineEnd(_ i: Int) -> Double {
        let start = starts[i]
        let next = i + 1 < starts.count ? starts[i + 1] : .infinity
        // YouTube's ends often run on to the next line, across a break.
        let end = ends.count == lines.count && ends[i] > start ? ends[i] : .infinity
        return min(end, start + Self.lineSeconds, next)
    }
}

public struct Account: Codable, Hashable, Sendable {
    public var name: String
    public var handle: String?
    public var photo: String?

    public init(name: String, handle: String? = nil, photo: String? = nil) {
        self.name = name
        self.handle = handle
        self.photo = photo
    }
}

/// A channel the signed-in Google account can act as.
public struct AccountChannel: Hashable, Sendable, Identifiable {
    public let account: Account
    /// The brand channel's page ID, nil for the login's own channel
    public let page: String?

    public var id: String { page ?? "" }
}

/// A failure fit to show: a sentence, never a URL or cookie.
public struct YTMError: Error, Hashable, Sendable, CustomStringConvertible {
    /// `unavailable` is a refusal a retry won't change, as for a song taken down
    public enum Kind: String, Hashable, Sendable {
        case network, http, parse, unplayable, unavailable, notSignedIn, notFound, refused
    }

    public var kind: Kind
    public var message: String
    /// The HTTP status, when the failure was one.
    public var status: Int?
    /// A network policy stopped the request, so playback can try again without the warm-up's restrictions
    package var constrained = false
    /// Definitely offline (no route, data disallowed, or roaming off), so retrying is pointless
    package var definiteOffline = false
    /// The connection was still being lost after a retry, so a caller with its own second try needn't start over
    package var retried = false

    public init(_ kind: Kind, _ message: String, status: Int? = nil) {
        self.kind = kind
        self.message = message
        self.status = status
    }

    public var description: String { message }
}

/// The sentence to show for a failure: YTMCore's own words, or the system's.
public func sentence(for error: any Error) -> String {
    (error as? YTMError)?.message ?? error.localizedDescription
}
