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
            switch try lookup(data, for: track) {
            case .lyrics(let found): return found
            case .instrumental: return nil
            case .miss: break
            }
        }
        // The exact lookup wants the length to the second, which a record a little off misses
        guard let data = try await get("/api/search", ["track_name": title, "artist_name": artist]) else { return nil }
        return try lyrics(searched: data, for: track)
    }

    /// Whether `lyrics` searches under the names `track` has, with nothing cut, as the hub is sent them
    static func searchesAsGiven(_ track: Track) -> Bool {
        guard let artist = LyricsMatch.artist(track) else { return true }
        return LyricsMatch.title(track.title) == track.title && artist == track.artistNames
    }

    /// Distinguishes a matching instrumental from a miss so `/api/get` skips `/api/search`
    static func lookup(_ data: Data, for track: Track) throws -> Lookup {
        let json = try LyricsSite.json(data)
        return lookup(json, for: track)
    }

    /// The first timed record of the track's song in a search's results, else the first untimed one
    static func lyrics(searched data: Data, for track: Track) throws -> Lyrics? {
        let json = try LyricsSite.json(data)
        var plain: Lyrics?
        for record in json.array {
            // Once an untimed fallback is in hand, only synced records can improve on it
            if plain != nil, record["syncedLyrics"].string == nil { continue }
            guard case .lyrics(let found) = lookup(record, for: track) else { continue }
            if found.isSynced { return found }
            plain = plain ?? found
        }
        return plain
    }

    /// Records under the names typed in, whatever song is playing, as they're picked by hand
    static func search(title: String, artist: String) async throws -> [LyricsSearch.Result] {
        guard let data = try await LyricsSite.get(host, "/api/search", ["track_name": title, "artist_name": artist.isEmpty ? nil : artist])
        else { return [] }
        return try results(data)
    }

    /// Each record with lyrics, in the site's order, the first of any that would list alike
    static func results(_ data: Data) throws -> [LyricsSearch.Result] {
        let json = try LyricsSite.json(data)
        var listed = Set<Listing>()
        return json.array.compactMap { record in
            guard let id = record["id"].int, let title = record["trackName"].string else { return nil }
            let synced = record["syncedLyrics"].string
            let plain = record["plainLyrics"].string
            guard synced != nil || plain != nil else { return nil }
            let artist = record["artistName"].string ?? ""
            let duration = record["duration"].double.flatMap { Int(exactly: $0.rounded()) }
            // Skip parsing duplicate uploads before touching LRC when every possible listing is already taken
            let syncedKey = Listing(title: title, artist: artist, duration: duration, synced: true)
            let plainKey = Listing(title: title, artist: artist, duration: duration, synced: false)
            if synced == nil {
                guard !listed.contains(plainKey) else { return nil }
            } else if listed.contains(syncedKey), plain == nil || listed.contains(plainKey) {
                return nil
            }
            guard let lyrics = lyrics(synced: synced, plain: plain) else { return nil }
            guard listed.insert(lyrics.isSynced ? syncedKey : plainKey).inserted else { return nil }
            return LyricsSearch.Result(source: .lrclib, record: String(id), title: title, artist: artist, duration: duration, lyrics: lyrics)
        }
    }

    /// What a search row shows
    private struct Listing: Hashable {
        let title: String
        let artist: String
        let duration: Int?
        let synced: Bool
    }

    /// The record picked, by its ID
    static func lyrics(record: String) async throws -> Lyrics? {
        // The path's built from a saved ID, so only digits get in
        guard !record.isEmpty, record.allSatisfy(\.isASCIIDigit),
              let data = try await LyricsSite.get(host, "/api/get/\(record)")
        else { return nil }
        let json = try LyricsSite.json(data)
        return lyrics(synced: json["syncedLyrics"].string, plain: json["plainLyrics"].string)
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
        let lines = Lyrics.lines(plain)
        return lines.count <= Lyrics.maxLines ? Lyrics(lines: lines, source: source) : nil
    }

    private static let source = LyricsSource.lrclib.credit
}
