import Foundation

/// Where a YouTube, YouTube Music or lily:// link leads, the inverse of the links in `Links.swift`
public enum LinkDestination: Hashable, Sendable {
    case song(String)
    case page(Route)

    /// Nil for anything else, so plain search text never reads as a link
    public init?(_ text: String) {
        guard let destination = Self.parse(text.trimmingCharacters(in: .whitespacesAndNewlines), lily: true) else { return nil }
        self = destination
    }

    private static let youtubeHosts: Set = ["music.youtube.com", "youtube.com", "www.youtube.com", "m.youtube.com"]

    private static func parse(_ text: String, lily: Bool) -> LinkDestination? {
        // Pasted links often come without a scheme
        guard let given = URLComponents(string: text),
              let parts = given.scheme == nil ? URLComponents(string: "https://" + text) : given,
              let host = parts.host?.lowercased()
        else { return nil }
        let path = parts.path.split(separator: "/").map(String.init)
        switch parts.scheme?.lowercased() {
        case "lily"? where lily:
            // lily://open?url=<link>, or the site's own paths with lily:// in front
            if host == "open", path.isEmpty { return value("url", in: parts).flatMap { parse($0, lily: false) } }
            return destination([host] + path, parts)
        case "http"?, "https"?:
            if host == "youtu.be" { return path.count == 1 ? song(path[0]) : nil }
            return youtubeHosts.contains(host) ? destination(path, parts) : nil
        default:
            return nil
        }
    }

    private static func destination(_ path: [String], _ parts: URLComponents) -> LinkDestination? {
        switch (path.first, path.count) {
        case ("watch"?, 1): value("v", in: parts).flatMap(song)
        case ("playlist"?, 1): value("list", in: parts).flatMap(valid).map { .page(.playlist($0)) }
        case ("browse"?, 2): browse(path[1])
        case ("channel"?, 2) where path[1].hasPrefix("UC"): valid(path[1]).map { .page(.artist($0)) }
        default: nil
        }
    }

    /// Only the browse IDs `Route.link` gives out, uploads being far longer than the rest
    private static func browse(_ id: String) -> LinkDestination? {
        let (album, artist) = (Renderers.uploadedAlbumPrefix, Renderers.uploadedArtistPrefix)
        if id.hasPrefix(album) || id.hasPrefix(artist) {
            guard (try? YTMusic.youtubeId(id, max: 1_024)) != nil else { return nil }
            return .page(id.hasPrefix(album) ? .album(id) : .artist(id))
        }
        guard let id = valid(id) else { return nil }
        if id.hasPrefix("MPRE") { return .page(.album(id)) }
        if id.hasPrefix("UC") { return .page(.artist(id)) }
        // Stripped as `Renderers.page` does, and must leave an ID behind
        if id.hasPrefix("VL") { return valid(Renderers.playlistId(id)).map { .page(.playlist($0)) } }
        if id.hasPrefix(Renderers.showPrefix) { return valid(String(id.dropFirst(Renderers.showPrefix.count))).map { .page(.podcast($0)) } }
        return nil
    }

    private static func song(_ id: String) -> LinkDestination? {
        (try? YTMusic.videoId(id)).map(LinkDestination.song)
    }

    private static func valid(_ id: String) -> String? {
        try? YTMusic.youtubeId(id)
    }

    private static func value(_ name: String, in parts: URLComponents) -> String? {
        parts.queryItems?.first { $0.name == name }?.value
    }
}
