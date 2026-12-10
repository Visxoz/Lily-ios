import Foundation

// Every model is Sendable and Codable: it crosses actors and is saved as is (session, history, the cached Home feed).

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

    private enum CodingKeys: String, CodingKey {
        case id, title, artists, album, duration, thumbnail, trackNumber, isVideo, upload, episode, showId, explicit, published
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
    public var seconds: Double { Double(duration ?? 0) }

    /// Quick with none to match, the usual case, as this runs over whole queues and batches.
    public func isBy(anyOf artists: [ArtistRef]) -> Bool {
        !artists.isEmpty && self.artists.contains { mine in artists.contains(where: mine.matches) }
    }
}

extension ArtistRef {
    public static func joined(_ artists: [ArtistRef]) -> String {
        artists.lazy.map(\.name).joined(separator: ", ")
    }

    /// The same artist by ID or by name, as some rows carry no ID and others an alias or a video uploader's channel.
    public func matches(_ other: ArtistRef) -> Bool {
        if let id, id == other.id { return true }
        return name.caseInsensitiveCompare(other.name) == .orderedSame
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

    /// A song card that plays `track`.
    public init(song track: Track) {
        self.init(
            kind: .song, id: track.id, title: track.title, subtitle: track.artistNames,
            thumbnail: track.thumbnail.map { Thumbnail.resized($0, edge: Thumbnail.card) }, track: track
        )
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
    public var thumbnail: String?
    /// The song is in it already.
    public var contains: Bool

    public init(id: String, title: String, thumbnail: String? = nil, contains: Bool = false) {
        self.id = id
        self.title = title
        self.thumbnail = thumbnail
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

    /// Older saves lack duets and background vocals
    public init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        lines = try file.decode([String].self, forKey: .lines)
        starts = try file.decode([Double].self, forKey: .starts)
        ends = try file.decode([Double].self, forKey: .ends)
        words = try file.decode([[Word]].self, forKey: .words)
        translations = try file.decode([String].self, forKey: .translations)
        romanised = try file.decode([String].self, forKey: .romanised)
        trailing = try file.decodeIfPresent(IndexSet.self, forKey: .trailing) ?? []
        background = try file.decodeIfPresent([String].self, forKey: .background) ?? []
        backgroundWords = try file.decodeIfPresent([[Word]].self, forKey: .backgroundWords) ?? []
        source = try file.decode(String.self, forKey: .source)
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

    /// The line active at a moment and the song time of the next change
    public struct Cue: Equatable, Sendable {
        public var line: String?
        public var next: Double?

        public init(line: String?, next: Double?) {
            self.line = line
            self.next = next
        }
    }

    /// Shortest instrumental gap after a line's end that clears it to a note
    private static let breakGap = 4.0
    /// Brief hold after a line's end so the last word doesn't vanish abruptly
    private static let breakLag = 0.5

    /// Active line and next transition in song time, handling duplicates, out-of-order duets and long breaks
    public func cue(at time: Double, offset: Double = 0) -> Cue? {
        guard isSynced, time.isFinite, offset.isFinite else { return nil }
        let songTime = time - offset + 0.001
        var activeIndex: Int?
        var activeStart = -Double.infinity
        var nextAny = Double.infinity
        var nextSung = Double.infinity
        for i in starts.indices {
            let start = starts[i]
            guard start.isFinite else { continue }
            if start <= songTime {
                if start >= activeStart {
                    activeStart = start
                    activeIndex = i
                }
            } else {
                if start < nextAny { nextAny = start }
                if start < nextSung, !Self.isBreak(lines[i]) { nextSung = start }
            }
        }
        var line = activeIndex.map { lines[$0] }.flatMap { Self.isBreak($0) ? nil : $0 }
        if line != nil, let index = activeIndex {
            // Word-synced sources without line ends (KuGou, QQ Music) carry the last word's end
            let end = ends.count == lines.count ? ends[index] : (words.count == lines.count ? words[index].last?.end : nil)
            if let end, end.isFinite, end > activeStart, nextAny - end >= Self.breakGap {
                let clearAt = end + Self.breakLag
                if songTime >= clearAt {
                    line = nil
                } else {
                    return Cue(line: line, next: clearAt + offset)
                }
            }
        }
        let next = line == nil ? nextSung : nextAny
        return Cue(line: line, next: next.isFinite ? next + offset : nil)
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
    public var sung: [Range<Double>]? {
        guard isSynced else { return nil }
        var spans: [(start: Double, end: Double)] = []
        for (i, line) in lines.enumerated() {
            // Background vocals are sung too, so no fade cuts them
            if backgroundWords.indices.contains(i) { spans += backgroundWords[i].map { (start: $0.start, end: $0.end) } }
            if words.indices.contains(i), !words[i].isEmpty {
                spans += words[i].map { (start: $0.start, end: $0.end) }
                continue
            }
            // A break still ends the line before
            guard !Self.isBreak(line) else { continue }
            spans.append((starts[i], lineEnd(i)))
        }
        // Checked before they become ranges, which trap on an end before the start.
        let valid = spans.filter { $0.start.isFinite && $0.end.isFinite && $0.start < $0.end }.sorted { $0.start < $1.start }
        var merged: [Range<Double>] = []
        for (start, end) in valid {
            if let last = merged.last, start - last.upperBound < Self.sungGap {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, end)
            } else {
                merged.append(start..<end)
            }
        }
        return merged.isEmpty ? nil : merged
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
