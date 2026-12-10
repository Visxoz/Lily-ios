import Foundation

/// LRCLIB's community lyrics, found by name and length, as it knows no video IDs.
enum LRCLIB {
    static let host = "lrclib.net"

    enum Lookup: Equatable, Sendable {
        case lyrics(Lyrics)
        case instrumental
        case miss
    }

    // shortcut: line timing only, its YAML `lyricsfile` has word timing for many songs, worth reading if lrc.red
    // goes quiet
    static func lyrics(for track: Track) async throws -> Lyrics? {
        try await lyrics(for: track) { path, items in
            try await LyricsSite.get(host, path, items)
        }
    }

    static func lyrics(
        for track: Track, get: (String, KeyValuePairs<String, String?>) async throws -> Data?
    ) async throws -> Lyrics? {
        guard let artist = LyricsMatch.artist(track), let duration = track.duration else { return nil }
        let title = LyricsMatch.title(track.title)
        if let data = try await get("/api/get", ["track_name": title, "artist_name": artist, "duration": String(duration)]) {
            switch lookup(data, for: track) {
            case .lyrics(let found): return found
            case .instrumental: return nil
            case .miss: break
            }
        }
        // The exact lookup wants the length to the second, which a record a little off misses
        guard let data = try await get("/api/search", ["track_name": title, "artist_name": artist]) else { return nil }
        return lyrics(searched: data, for: track)
    }

    /// Whether `lyrics` searches under the names `track` has, with nothing cut, as the hub is sent them
    static func searchesAsGiven(_ track: Track) -> Bool {
        guard let artist = LyricsMatch.artist(track) else { return true }
        return LyricsMatch.title(track.title) == track.title && artist == track.artistNames
    }

    /// Distinguishes a matching instrumental from a miss so `/api/get` skips `/api/search`
    static func lookup(_ data: Data, for track: Track) -> Lookup {
        guard let json = try? JSON(data: data) else { return .miss }
        return lookup(json, for: track)
    }

    /// Nil unless the answer is the track's song and has words, LRCLIB gives its nearest record within a
    /// couple of seconds, which can be another song altogether
    static func lyrics(_ data: Data, for track: Track) -> Lyrics? {
        if case .lyrics(let found) = lookup(data, for: track) { found } else { nil }
    }

    /// The first timed record of the track's song in a search's results, else the first untimed one
    static func lyrics(searched data: Data, for track: Track) -> Lyrics? {
        guard let json = try? JSON(data: data) else { return nil }
        var plain: Lyrics?
        for record in json.array {
            guard case .lyrics(let found) = lookup(record, for: track) else { continue }
            if found.isSynced { return found }
            plain = plain ?? found
        }
        return plain
    }

    private static func lookup(_ json: JSON, for track: Track) -> Lookup {
        guard let title = json["trackName"].string, let artist = json["artistName"].string,
              LyricsMatch.sameSong(track, title: title, artist: artist, duration: json["duration"].double)
        else { return .miss }
        if json["instrumental"].bool == true { return .instrumental }
        return lyrics(synced: json["syncedLyrics"].string, plain: json["plainLyrics"].string).map(Lookup.lyrics) ?? .miss
    }

    static func lyrics(synced: String?, plain: String?) -> Lyrics? {
        if let synced, let lyrics = LRC.lyrics(synced, source: source) { return lyrics }
        guard let plain, !plain.allSatisfy(\.isWhitespace) else { return nil }
        return Lyrics(lines: Lyrics.lines(plain), source: source)
    }

    private static let source = LyricsSource.lrclib.credit
}
