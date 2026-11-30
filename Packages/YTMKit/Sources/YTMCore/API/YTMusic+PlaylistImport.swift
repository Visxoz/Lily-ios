import Foundation

/// An import row's search result
public enum SongMatch: Equatable, Sendable {
    case song(Track)
    case none
    /// Failed, or skipped after too many failures
    case failed
}

extension YTMusic {
    private static let searchesAtOnce = 3
    /// Failures in a row that mean YouTube is refusing
    private static let failuresToStop = 5

    /// One search per distinct title and artist, rows left unasked reported failed
    @concurrent
    public func findSongs(for rows: [ImportRow], found: @Sendable ([ImportRow], SongMatch) async -> Void) async {
        await Self.findSongs(for: rows, found: found) { query in
            do {
                guard case .tracks(let songs)? = try await self.search(query, .songs) else { return [] }
                return songs.tracks
            } catch {
                return nil
            }
        }
    }

    /// `search` answers nil when it fails
    static func findSongs(
        for rows: [ImportRow], found: @Sendable ([ImportRow], SongMatch) async -> Void,
        search: @escaping @Sendable (String) async -> [Track]?
    ) async {
        // Rows differing by album or length share a search
        var seen = Set<ImportRow>(), queries: [String] = [], asking: [String: [ImportRow]] = [:]
        for row in rows where row.videoId == nil && seen.insert(row).inserted {
            let query = "\(row.title) \(row.artist)"
            if asking[query] == nil { queries.append(query) }
            asking[query, default: []].append(row)
        }
        var failures = 0
        let unasked = await queries.concurrently(searchesAtOnce) { query in
            (query: query, songs: await search(query))
        } take: { answer in
            let rows = asking[answer.query] ?? []
            guard let songs = answer.songs else {
                failures += 1
                await found(rows, .failed)
                return failures < failuresToStop
            }
            failures = 0
            for row in rows { await found([row], row.song(among: songs).map(SongMatch.song) ?? SongMatch.none) }
            return true
        }
        guard !unasked.isEmpty, !Task.isCancelled else { return }
        await found(unasked.flatMap { asking[$0] ?? [] }, .failed)
    }
}

extension ImportRow {
    /// The first of the same edition, by length, else album or every artist
    func song(among tracks: [Track]) -> Track? {
        tracks.first { track in
            guard !track.isVideo, LyricsMatch.sameEdition(track.title, title) else { return false }
            if let duration { return LyricsMatch.sameSong(track, title: title, artist: artist, duration: duration) }
            guard LyricsMatch.sameName(track, title: title, artist: artist) else { return false }
            // Spotify often files songs under a single or compilation
            if !album.isEmpty, let theirs = track.album, LyricsMatch.sameAlbum(theirs.name, album) { return true }
            return LyricsMatch.allArtists(track, artist: artist)
        }
    }
}
