import Foundation

/// NetEase Cloud Music's line-timed lyrics, strong on Chinese, Japanese and Korean songs.
enum NetEase {
    static let host = "music.163.com"
    static let source = LyricsSource.netease.credit
    /// Each search result costs a lyrics request, so the list stays short
    private static let pageSize = 5

    struct Song: Equatable, Sendable {
        let id: String
        let title: String
        let artist: String
        let duration: Double
    }

    /// Two requests, a search then the nearest-length match's lyrics
    static func lyrics(for track: Track) async throws -> Lyrics? {
        guard let artist = LyricsMatch.artist(track), track.duration != nil,
              let found = try await search("\(LyricsMatch.title(track.title)) \(artist)"),
              let record = id(in: found, for: track)
        else { return nil }
        return try await lyrics(record: record)
    }

    /// Songs under the names typed in with their lyrics, fetched side by side as the search carries none
    static func search(title: String, artist: String) async throws -> [LyricsSearch.Result] {
        guard let found = try await search(artist.isEmpty ? title : "\(title) \(artist)") else { return [] }
        let hits = songs(in: found)
        let texts = await withTaskGroup(of: (Int, Lyrics?).self) { group in
            for (index, song) in hits.enumerated() {
                group.addTask { (index, try? await lyrics(record: song.id)) }
            }
            return await group.reduce(into: [Int: Lyrics]()) { $0[$1.0] = $1.1 }
        }
        return hits.indices.compactMap { index in
            let song = hits[index]
            return texts[index].map {
                LyricsSearch.Result(
                    source: .netease, record: song.id, title: song.title, artist: song.artist,
                    duration: Int(exactly: song.duration.rounded()), lyrics: $0
                )
            }
        }
    }

    /// A song's lyrics by its ID
    static func lyrics(record: String) async throws -> Lyrics? {
        // The ID comes from a save or a search, so only digits get in
        guard !record.isEmpty, record.allSatisfy(\.isASCIIDigit),
              let data = try await LyricsSite.get(host, "/api/song/lyric", ["id": record, "lv": "1"])
        else { return nil }
        return lyrics(data)
    }

    private static func search(_ keywords: String) async throws -> Data? {
        try await LyricsSite.get(host, "/api/search/get", ["s": keywords, "type": "1", "limit": "\(pageSize)", "offset": "0"])
    }

    static func songs(in results: Data) -> [Song] {
        guard let json = try? JSON(data: results) else { return [] }
        return json["result", "songs"].array.compactMap { song in
            guard let id = song["id"].int, let title = song["name"].string, let ms = song["duration"].double else { return nil }
            let artist = song["artists"].array.compactMap { $0["name"].string }.joined(separator: ", ")
            return Song(id: String(id), title: title, artist: artist, duration: ms / 1000)
        }
    }

    /// The ID of the nearest-length result that's the track's own song
    static func id(in results: Data, for track: Track) -> String? {
        guard let length = track.duration else { return nil }
        return songs(in: results)
            .filter { LyricsMatch.sameSong(track, title: $0.title, artist: $0.artist, duration: $0.duration) }
            .min { abs($0.duration - Double(length)) < abs($1.duration - Double(length)) }?.id
    }

    /// Nil for an instrumental or a song without timed lyrics
    static func lyrics(_ data: Data) -> Lyrics? {
        guard let json = try? JSON(data: data), json["code"].int == 200, json["pureMusic"].bool != true,
              let text = json["lrc", "lyric"].string
        else { return nil }
        // Credits head the file or sit at time zero, so the same shape once singing starts is a sung line
        var head = true
        var dropped = false
        let lines = text.split(whereSeparator: \.isNewline)
        var kept: [Substring] = []
        kept.reserveCapacity(lines.count)
        for line in lines {
            let close = line.first == "[" ? line.firstIndex(of: "]") : nil
            let words = close.map { line[line.index(after: $0)...] } ?? line
            let atZero = close.map { end in line.dropFirst()[..<end].allSatisfy { "0:.".contains($0) } } == true
            if head || atZero, isCredit(words) {
                dropped = true
                continue
            }
            // A credit whose name has spaces still heads the file, so only text without " : " ends it
            if !words.allSatisfy(\.isWhitespace), !(words.utf8.contains(UInt8(ascii: ":")) && words.firstRange(of: " : ") != nil) {
                head = false
            }
            kept.append(line)
        }
        return LRC.lyrics(dropped ? kept.joined(separator: "\n") : text, source: source)
    }

    /// " 作词 : Name" after its stamp, the credits NetEase times as if they were sung
    private static func isCredit(_ words: Substring) -> Bool {
        guard words.utf8.contains(UInt8(ascii: ":")) else { return false }
        let text = words.drop(while: \.isWhitespace)
        guard let colon = text.firstRange(of: " : ") else { return false }
        return !text[..<colon.lowerBound].contains(where: \.isWhitespace)
    }
}
