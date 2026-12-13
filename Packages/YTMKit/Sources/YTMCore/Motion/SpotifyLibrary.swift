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
    struct Page<Item> {
        let items: [Item]
        let read: Int
        let total: Int
    }

    /// Liked Songs' query or a playlist's, chosen once as they differ in name, variables and the answer's shape
    struct TrackQuery {
        let operation: String
        let hash: String?
        let variables: [String: Any]
        /// Where the songs sit in the answer, and the key each one's data is under
        let list: [String]
        let entry: String

        init(uri: String, config: Config) {
            if uri == SpotifyCanvas.likedSongs {
                operation = "fetchLibraryTracks"
                hash = config.liked
                variables = [:]
                list = ["data", "me", "library", "tracks"]
                entry = "track"
            } else {
                operation = "fetchPlaylistContents"
                hash = config.playlist
                variables = ["uri": uri, "includeEpisodeContentRatingsV2": true]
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
        try await pages(cap: .max, failing: unreadLibrary) { offset in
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
        let found = try await pages(cap: ImportRow.maxRows, failing: unreadPlaylist) { offset in
            let variables = query.variables.merging(["offset": offset, "limit": trackPage]) { $1 }
            let answer = try await pathfinder(
                query.operation, hash: query.hash, variables, session: session, networks: .asked
            )
            guard let page = query.tracks(in: answer) else { throw unreadPlaylist }
            return page
        }
        return (found.items, found.cut)
    }

    /// From the first entry until Spotify's count or `cap` items, each page starting where the last ended, `cut` when
    /// more were left, `failing` when a page comes back empty short of the count
    static func pages<Item>(
        cap: Int, failing unread: YTMError, _ fetch: (Int) async throws -> Page<Item>
    ) async throws -> (items: [Item], cut: Bool) {
        var items: [Item] = [], offset = 0
        while true {
            try Task.checkCancellation()
            let page = try await fetch(offset)
            if offset == 0, page.total > 0 { items.reserveCapacity(min(page.total, cap)) }
            items += page.items
            offset += page.read
            let whole = offset >= page.total
            if whole || items.count >= cap { return (Array(items.prefix(cap)), !whole || items.count > cap) }
            // Ending there would import part unseen, and asking again would never end
            if page.read == 0 { throw unread }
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
