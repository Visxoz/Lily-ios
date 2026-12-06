import Foundation

/// Where another app's listening came from
public enum HistorySource: String, Codable, Sendable {
    case spotify, takeout, lastFM

    /// Lily scrobbles and reports plays to YouTube, so these hold its own plays too
    var holdsLilyPlays: Bool { self != .spotify }
}

/// Another app's plays, each song once
public struct ListeningHistory: Sendable {
    struct Play: Sendable {
        /// Its place in `songs`
        let song: Int
        let at: Date
        /// Nil when the history gives no time, the song's length stands in
        let seconds: Double?
    }

    /// Nil until a file says which
    public private(set) var source: HistorySource?
    public private(set) var songs: [ImportRow] = []
    /// The first this many are worth a search, the rest only add time
    public private(set) var searched = 0
    private(set) var plays: [Play] = []
    /// Each song's place in `songs`
    private var places: [ImportRow: Int] = [:]
    /// Spotify's yearly files repeat its extended history, so only the first file's kind is read
    private var extended: Bool?

    /// Spotify counts a stream from 30 s, shorter ones are skips
    private static let counted = 30.0
    private static let plain = Date.ISO8601FormatStyle()
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    public init() {}

    init(source: HistorySource) {
        self.source = source
    }

    /// Ranked for Replay and never appended to, so `places` stays empty
    init(source: HistorySource, songs: [ImportRow], plays: [Play], searched: Int) {
        self.source = source
        self.songs = songs
        self.plays = plays
        self.searched = searched
    }

    public var isEmpty: Bool { plays.isEmpty }

    /// Adds a Spotify or Google Takeout file's plays, false for any other file or one from another source
    public mutating func read(_ data: Data) -> Bool {
        guard let file = try? JSON(data: data), file.isArray else { return false }
        let entries = file.array
        guard let found = entries.lazy.compactMap(Self.kind).first, source.map({ $0 == found }) ?? true else { return false }
        let isExtended = found == .spotify && entries.contains { $0["ms_played"].exists }
        guard extended.map({ $0 == isExtended }) ?? true else { return false }
        source = found
        extended = isExtended
        if found == .spotify {
            for entry in entries {
                guard let play = Self.spotifyPlay(entry) else { continue }
                append(play.row, at: play.at, seconds: play.seconds)
            }
            return true
        }
        // YouTube's own videos left out
        let watched = entries.filter { $0["header"].string == "YouTube Music" && $0["titleUrl"].string?.contains("watch?v=") == true }
        let wording = Self.wording(watched.compactMap { $0["title"].string })
        for entry in watched {
            guard let title = entry["title"].string, title.count > wording.prefix + wording.suffix, let at = Self.date(entry["time"].string) else { continue }
            let channel = entry["subtitles"][0]["name"].string ?? ""
            let artist = channel.hasSuffix(" - Topic") ? String(channel.dropLast(8)) : channel
            append(title: String(title.dropFirst(wording.prefix).dropLast(wording.suffix)), artist: artist, album: "", at: at)
        }
        return true
    }

    /// Takeout's and Last.fm's plays, which give no time
    mutating func append(title: String, artist: String, album: String, at date: Date) {
        guard let row = ImportRow(checking: title, artist: artist, album: album, duration: nil, videoId: nil) else { return }
        append(row, at: date, seconds: nil)
    }

    private mutating func append(_ row: ImportRow, at date: Date, seconds: Double?) {
        let place = places[row] ?? songs.count
        if place == songs.count {
            songs.append(row)
            places[row] = place
        }
        plays.append(Play(song: place, at: date, seconds: seconds))
    }

    private static func kind(_ entry: JSON) -> HistorySource? {
        if entry["ms_played"].exists || entry["msPlayed"].exists { return .spotify }
        return entry["header"].exists && entry["time"].exists ? .takeout : nil
    }

    /// Nil for a podcast, a skip or one without a name
    private static func spotifyPlay(_ entry: JSON) -> (row: ImportRow, at: Date, seconds: Double)? {
        // The extended history's names, else the yearly one's whose time is UTC to the minute
        let extended = entry["ms_played"].exists
        let title = entry[extended ? "master_metadata_track_name" : "trackName"].string ?? ""
        let artist = entry[extended ? "master_metadata_album_artist_name" : "artistName"].string ?? ""
        let album = extended ? entry["master_metadata_album_album_name"].string ?? "" : ""
        let end = extended ? date(entry["ts"].string) : entry["endTime"].string.flatMap { date($0.replacingOccurrences(of: " ", with: "T") + ":00Z") }
        guard let seconds = entry[extended ? "ms_played" : "msPlayed"].double.map({ $0 / 1000 }), seconds >= counted, seconds < 86_400,
              let end, let row = ImportRow(checking: title, artist: artist, album: album, duration: nil, videoId: nil)
        else { return nil }
        // Spotify times a stream's end
        return (row, end - seconds, seconds)
    }

    /// Takeout wraps every title in its language's words, as Watched in English, so what all share is cut back to a space
    static func wording(_ titles: [String]) -> (prefix: Int, suffix: Int) {
        // English's is known, so a first word every song shares stays
        if titles.allSatisfy({ $0.hasPrefix("Watched ") }) { return (8, 0) }
        guard let first = titles.first, titles.contains(where: { $0 != first }) else { return (0, 0) }
        var prefix = first.count, suffix = first.count
        for title in titles where prefix > 0 || suffix > 0 {
            prefix = zip(first.prefix(prefix), title).prefix { $0 == $1 }.count
            suffix = zip(first.suffix(suffix).reversed(), title.reversed()).prefix { $0 == $1 }.count
        }
        let head = first.prefix(prefix), tail = first.suffix(suffix)
        return (
            head.lastIndex(of: " ").map { head.distance(from: head.startIndex, to: $0) + 1 } ?? 0,
            tail.firstIndex(of: " ").map { tail.distance(from: $0, to: tail.endIndex) } ?? 0
        )
    }

    private static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        // Takeout's times mostly carry milliseconds, so the likelier style goes first
        let (likely, other) = text.contains(".") ? (fractional, plain) : (plain, fractional)
        return (try? likely.parse(text)) ?? (try? other.parse(text))
    }
}
