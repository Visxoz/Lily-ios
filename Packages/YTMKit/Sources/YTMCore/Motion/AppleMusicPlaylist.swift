import Foundation

/// A public Apple Music playlist from its link
public struct AppleMusicPlaylist: Hashable, Sendable {
    let storefront: String
    let id: String

    /// A `music.apple.com/<storefront>/playlist/` link, with or without the playlist's name, nil for anything else
    public init?(link text: String) {
        guard let link = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              link.scheme == "https", link.host == "music.apple.com"
        else { return nil }
        let path = link.percentEncodedPath.split(separator: "/")
        guard (3...4).contains(path.count), path[1] == "playlist", let id = path.last,
              path[0].utf8.count == 2, path[0].utf8.allSatisfy({ (97...122).contains($0) }),
              id.hasPrefix("pl."), (4...100).contains(id.utf8.count),
              id.dropFirst(3).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { return nil }
        storefront = String(path[0])
        self.id = String(id)
    }
}

extension MotionArtwork {
    /// `cut` when it holds more than `ImportRow.maxRows` songs
    public func appleMusicRows(of playlist: AppleMusicPlaylist) async throws -> (name: String, rows: [ImportRow], cut: Bool) {
        try await catalogue.rows(of: playlist)
    }
}

extension AppleMusicCatalogue {
    /// The most Apple gives at once
    private static let trackPage = 300
    private static let trackFields = "name,artistName,albumName,durationInMillis"
    private static let unreadPlaylist = YTMError(.parse, String(localized: "Apple Music's playlist couldn't be read."))

    /// On any network, as the user asked
    func rows(of playlist: AppleMusicPlaylist) async throws -> (name: String, rows: [ImportRow], cut: Bool) {
        let found = try await authorised(cellular: true, asked: true) { jwt in
            try await Self.rows(of: playlist, jwt: jwt)
        }
        guard let found else { throw YTMError(.network, String(localized: "Apple Music couldn't be reached.")) }
        return found
    }

    @concurrent
    private static func rows(of playlist: AppleMusicPlaylist, jwt: String) async throws -> (name: String, rows: [ImportRow], cut: Bool) {
        let path = "\(playlist.storefront)/playlists/\(playlist.id)"
        let details = try await answer(path, [
            "include": "tracks",
            "limit[tracks]": "\(trackPage)",
            "fields[playlists]": "name,trackCount",
            "fields[songs]": trackFields,
            "fields[music-videos]": trackFields,
        ], jwt: jwt)["data"][0]
        let count = details["attributes", "trackCount"].int
        guard let name = details["attributes", "name"].string,
              let first = page(of: details["relationships", "tracks"], from: 0, count: count)
        else { throw unreadPlaylist }
        let found = try await SpotifyCanvas.pages(pageSize: trackPage, cap: ImportRow.maxRows, failing: unreadPlaylist) { offset in
            if offset == 0 { return first }
            let tracks = try await answer("\(path)/tracks", [
                "offset": "\(offset)",
                "limit": "\(trackPage)",
                "fields[songs]": trackFields,
                "fields[music-videos]": trackFields,
            ], jwt: jwt)
            guard let page = page(of: tracks, from: offset, count: count) else { throw unreadPlaylist }
            return page
        }
        return (name, found.items, found.cut)
    }

    @concurrent
    private static func answer(_ path: String, _ items: KeyValuePairs<String, String?>, jwt: String) async throws -> JSON {
        try JSON(data: await ThirdParty.shared.data(for: request(path, items, jwt: jwt, cellular: true, constrained: true)))
    }

    /// The list ends where Apple names no next page, `count` only says how many pages to ask for at once, nil for an
    /// answer in another shape
    static func page(of tracks: JSON, from start: Int, count: Int?) -> SpotifyCanvas.Page<ImportRow>? {
        guard tracks["data"].isArray else { return nil }
        let entries = tracks["data"].array
        let items = entries.compactMap(row)
        guard let next = tracks["next"].string else {
            return SpotifyCanvas.Page(items: items, read: entries.count, total: start + entries.count)
        }
        guard let offset = URLComponents(string: next)?.queryItems?.first(where: { $0.name == "offset" })?.value.flatMap({ Int($0) }),
              (start + 1...start + trackPage).contains(offset)
        else { return nil }
        return SpotifyCanvas.Page(items: items, read: offset - start, total: max(count ?? 0, offset + 1))
    }

    private static func row(_ track: JSON) -> ImportRow? {
        let song = track["attributes"]
        return ImportRow(
            checking: song["name"].string ?? "", artist: song["artistName"].string ?? "", album: song["albumName"].string ?? "",
            // A video's intro would keep its length from ever matching the song's
            duration: track["type"].string == "music-videos" ? nil : song["durationInMillis"].double.map { $0 / 1000 }, videoId: nil
        )
    }
}
