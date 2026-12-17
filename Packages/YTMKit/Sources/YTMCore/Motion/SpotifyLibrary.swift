import Foundation

/// A playlist in the Spotify library signed in to, Liked Songs among them
public struct SpotifyPlaylist: Hashable, Identifiable, Sendable {
    public let uri: String
    public let name: String
    /// Liked Songs alone, as the library counts no other
    public let count: Int?

    public var id: String { uri }
}

extension SpotifyPlaylist {
    /// A shared playlist from a pasted link, which names it no further
    public init?(link text: String, name: String) {
        guard let uri = Self.uri(link: text) else { return nil }
        self.init(uri: uri, name: name, count: nil)
    }

    /// An `open.spotify.com/playlist/` link or `spotify:playlist:` URI as the URI, nil for anything else
    static func uri(link text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "spotify:playlist:"
        let id: Substring
        if text.hasPrefix(prefix) {
            id = text.dropFirst(prefix.count)
        } else {
            // `spotify.link` short links are passed over, as resolving one asks a host outside the allowlist
            guard let link = URLComponents(string: text), link.scheme == "https", link.host == "open.spotify.com" else { return nil }
            var path = link.path.split(separator: "/")[...]
            if path.first?.hasPrefix("intl-") == true { path = path.dropFirst() }
            guard path.count == 2, path.first == "playlist", let last = path.last else { return nil }
            id = last
        }
        guard id.utf8.count == 22, id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) })
        else { return nil }
        return prefix + id
    }
}

extension MotionArtwork {
    public func spotifyPlaylists() async throws -> [SpotifyPlaylist] {
        try await canvas.playlists()
    }

    /// `cut` when it holds more than `ImportRow.maxRows` songs
    public func spotifyRows(of playlist: SpotifyPlaylist) async throws -> (rows: [ImportRow], cut: Bool) {
        try await canvas.rows(of: playlist.uri)
    }
}

/// The library read as the web player reads it, for playlist import
extension SpotifyCanvas {
    /// How many entries a page held and Spotify's count of them all, as songs it can't import are passed over
    struct Page<Item: Sendable>: Sendable {
        let items: [Item]
        let read: Int
        let total: Int
    }

    /// Liked Songs' query or a playlist's, chosen once as they differ in name, variables and the answer's shape
    struct TrackQuery: Sendable {
        let operation: String
        let hash: String?
        private let playlistURI: String?
        /// Where the songs sit in the answer, and the key each one's data is under
        let list: [String]
        let entry: String

        var variables: [String: Any] {
            playlistURI.map { ["uri": $0, "includeEpisodeContentRatingsV2": true] } ?? [:]
        }

        init(uri: String, config: Config) {
            if uri == SpotifyCanvas.likedSongs {
                operation = "fetchLibraryTracks"
                hash = config.liked
                playlistURI = nil
                list = ["data", "me", "library", "tracks"]
                entry = "track"
            } else {
                operation = "fetchPlaylistContents"
                hash = config.playlist
                playlistURI = uri
                list = ["data", "playlistV2", "content"]
                entry = "itemV2"
            }
        }

        /// Local files, episodes and entries gone from Spotify passed over, nil for an answer in another shape
        func tracks(in answer: JSON) -> Page<ImportRow>? {
            SpotifyCanvas.page(of: list.reduce(answer) { $0[$1] }) { SpotifyCanvas.row($0[entry, "data"]) }
        }
    }

    static let likedSongs = "spotify:collection:tracks"
    private static let libraryPage = 50
    private static let trackPage = 100
    private static let pageWidth = 4
    private static let unreadLibrary = YTMError(.parse, String(localized: "Spotify's library couldn't be read."))
    private static let unreadPlaylist = YTMError(.parse, String(localized: "Spotify's playlist couldn't be read."))

    func playlists() async throws -> [SpotifyPlaylist] {
        try await signedIn(.asked) { session in try await Self.playlists(session: session) }
    }

    func rows(of uri: String) async throws -> (rows: [ImportRow], cut: Bool) {
        try await signedIn(.asked) { session in try await Self.rows(of: uri, session: session) }
    }

    @concurrent
    private static func playlists(session: Session) async throws -> [SpotifyPlaylist] {
        try await pages(pageSize: libraryPage, cap: .max, failing: unreadLibrary) { offset in
            // Liked Songs and playlists in folders listed with the rest
            let variables: [String: Any] = [
                "filters": ["Playlists"], "order": NSNull(), "textFilter": NSNull(), "features": ["LIKED_SONGS"],
                "limit": libraryPage, "offset": offset, "flatten": true, "folderUri": NSNull(), "includeFoldersWhenFlattening": true,
            ]
            let answer = try await pathfinder(
                "libraryV3", hash: session.config.library, variables, session: session, networks: .asked
            )
            guard let page = library(in: answer) else { throw unreadLibrary }
            return page
        }.items
    }

    @concurrent
    private static func rows(of uri: String, session: Session) async throws -> (rows: [ImportRow], cut: Bool) {
        let query = TrackQuery(uri: uri, config: session.config)
        let found = try await pages(pageSize: trackPage, cap: ImportRow.maxRows, failing: unreadPlaylist) { offset in
            let variables = query.variables.merging(["offset": offset, "limit": trackPage]) { $1 }
            let answer = try await pathfinder(
                query.operation, hash: query.hash, variables, session: session, networks: .asked
            )
            guard let page = query.tracks(in: answer) else { throw unreadPlaylist }
            return page
        }
        return (found.items, found.cut)
    }

    /// From the first entry until Spotify's count or `cap` items, fetching full pages in parallel after offset 0 reveals
    /// the total while keeping exact offset order, `cut` when more were left, `failing` on an empty page short of total
    static func pages<Item: Sendable>(
        pageSize: Int = trackPage, cap: Int, width: Int = pageWidth, failing unread: YTMError,
        _ fetch: @escaping @Sendable (Int) async throws -> Page<Item>
    ) async throws -> (items: [Item], cut: Bool) {
        var items: [Item] = [], offset = 0, total = 0
        // Every page lands here in offset order, true once Spotify's count or the cap is reached
        func take(_ page: Page<Item>, at start: Int) throws -> Bool {
            items += page.items
            offset = start + page.read
            total = page.total
            if offset >= total || items.count >= cap { return true }
            // Ending there would import part unseen, and asking again would never end
            if page.read == 0 { throw unread }
            return false
        }
        try Task.checkCancellation()
        let first = try await fetch(0)
        if first.total > 0 { items.reserveCapacity(min(first.total, cap, 4_096)) }
        var finished = try take(first, at: 0)
        var sequential = first.read != pageSize || width <= 1
        while !finished {
            try Task.checkCancellation()
            if sequential {
                finished = try take(try await fetch(offset), at: offset)
                continue
            }
            // Never ask past the cap, written so a cap of .max can't overflow
            let remaining = cap - items.count
            let wanted = min(width, remaining / pageSize + (remaining % pageSize == 0 ? 0 : 1))
            let starts = Array(stride(from: offset, to: min(total, offset + wanted * pageSize), by: pageSize))
            let landed = try await batch(starts, fetch)
            for (start, result) in zip(starts, landed) {
                let page = try result.get()
                finished = try take(page, at: start)
                if finished { break }
                if page.read != pageSize {
                    // A short or oversized page shifts later offsets, so step sequentially from its end
                    sequential = true
                    break
                }
            }
        }
        return (Array(items.prefix(cap)), offset < total || items.count > cap)
    }

    /// Pages fetched together and handed back in `starts` order, a failure past the list's real end is never read
    private static func batch<Item: Sendable>(
        _ starts: [Int], _ fetch: @escaping @Sendable (Int) async throws -> Page<Item>
    ) async throws -> [Result<Page<Item>, any Error>] {
        try await withThrowingTaskGroup(of: (Int, Result<Page<Item>, any Error>).self) { group in
            for (index, start) in starts.enumerated() {
                group.addTask {
                    do {
                        return (index, .success(try await fetch(start)))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var landed: [(Int, Result<Page<Item>, any Error>)] = []
            landed.reserveCapacity(starts.count)
            for try await pair in group { landed.append(pair) }
            return landed.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    /// Folders passed over, nil for an answer in another shape
    static func library(in answer: JSON) -> Page<SpotifyPlaylist>? {
        page(of: answer["data", "me", "libraryV3"]) { entry in
            let data = entry["item", "data"]
            guard let uri = data["uri"].string, let name = data["name"].string, data["__typename"].string == "Playlist" || uri == likedSongs
            else { return nil }
            return SpotifyPlaylist(uri: uri, name: name, count: data["count"].int)
        }
    }

    private static func page<Item>(of list: JSON, _ item: (JSON) -> Item?) -> Page<Item>? {
        guard list["items"].isArray, let total = list["totalCount"].int else { return nil }
        let entries = list["items"].array
        return Page(items: entries.compactMap(item), read: entries.count, total: total)
    }

    /// Artists joined as Exportify joins them
    private static func row(_ track: JSON) -> ImportRow? {
        guard track["__typename"].string == "Track", let title = track["name"].string else { return nil }
        // A playlist's songs name it `trackDuration`, Liked Songs `duration`
        let milliseconds = track["trackDuration", "totalMilliseconds"].double ?? track["duration", "totalMilliseconds"].double
        return ImportRow(
            checking: title, artist: track["artists", "items"].array.compactMap { $0["profile", "name"].string }.joined(separator: ", "),
            album: track["albumOfTrack", "name"].string ?? "", duration: milliseconds.map { $0 / 1000 }, videoId: nil
        )
    }
}
