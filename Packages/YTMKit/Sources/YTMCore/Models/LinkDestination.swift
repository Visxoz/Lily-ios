import Foundation

/// Where a YouTube, YouTube Music or lily:// link leads, the inverse of the links in `Links.swift`
public enum LinkDestination: Hashable, Sendable {
    /// `start` in seconds, from the link's `t=`
    case song(String, start: Int = 0)
    case page(Route)
    case jam(JamInvite)

    /// Nil for anything else, so plain search text never reads as a link
    public init?(_ text: String) {
        guard let destination = Self.parse(text.trimmingCharacters(in: .whitespacesAndNewlines)[...], lily: true) else { return nil }
        self = destination
    }

    init?(substring text: Substring) {
        guard let destination = Self.parse(text, lily: true) else { return nil }
        self = destination
    }

    private static let youtubeHosts: Set = ["music.youtube.com", "youtube.com", "www.youtube.com", "m.youtube.com"]
    private static let musicWatchPrefix = "https://music.youtube.com/watch?v="

    private static func parse(_ text: Substring, lily: Bool) -> LinkDestination? {
        // Fast path for plain Lily/YTM song links without query extras
        if text.hasPrefix(musicWatchPrefix) {
            let tail = text.dropFirst(musicWatchPrefix.count)
            if tail.utf8.count == 11, tail.isYouTubeIDText {
                return .song(String(tail), start: 0)
            }
        }
        if lily, let invite = JamInvite.link(text) { return .jam(invite) }
        guard containsASCII(text, needle: "youtu") || (lily && containsASCII(text, needle: "lily")) else { return nil }
        let raw = String(text)
        guard !JamInvite.isPrivateText(raw) else { return nil }
        // Pasted links often come without a scheme
        guard let given = URLComponents(string: raw),
              let parts = given.scheme == nil ? URLComponents(string: "https://" + raw) : given,
              let host = parts.host?.lowercased()
        else { return nil }
        let path = parts.path.split(separator: "/").map(String.init)
        switch parts.scheme?.lowercased() {
        case "lily"? where lily:
            // lily://open?url=<link>, or the site's own paths with lily:// in front
            if host == "open", path.isEmpty {
                guard let link = value("url", in: parts).flatMap({ parse($0[...], lily: false) }) else { return nil }
                // An unencoded inner link leaves its &t= out here, so the outer one counts
                if case .song(let id, 0) = link { return .song(id, start: start(in: parts)) }
                return link
            }
            // Windows' inbound form for shortcuts and other tools
            if host == "play", path.count == 1 { return song(path[0], parts) }
            return destination([host] + path, parts)
        case "http"?, "https"?:
            if host == "youtu.be" { return path.count == 1 ? song(path[0], parts) : nil }
            return youtubeHosts.contains(host) ? destination(path, parts) : nil
        default:
            return nil
        }
    }

    private static func containsASCII(_ text: some StringProtocol, needle: StaticString) -> Bool {
        let utf8 = text.utf8
        let needleCount = needle.utf8CodeUnitCount
        guard utf8.count >= needleCount else { return false }
        let first = needle.withUTF8Buffer { $0[0] }
        var start = utf8.startIndex
        var remaining = utf8.count
        while remaining >= needleCount {
            var byte = utf8[start]
            if byte >= 65, byte <= 90 { byte |= 0x20 }
            if byte == first {
                let matched = needle.withUTF8Buffer { nb in
                    var i = utf8.index(after: start)
                    for j in 1..<needleCount {
                        var next = utf8[i]
                        if next >= 65, next <= 90 { next |= 0x20 }
                        if next != nb[j] { return false }
                        utf8.formIndex(after: &i)
                    }
                    return true
                }
                if matched { return true }
            }
            utf8.formIndex(after: &start)
            remaining -= 1
        }
        return false
    }

    private static func destination(_ path: [String], _ parts: URLComponents) -> LinkDestination? {
        switch (path.first, path.count) {
        case ("watch"?, 1): value("v", in: parts).flatMap { song($0, parts) }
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

    private static func song(_ id: String, _ parts: URLComponents) -> LinkDestination? {
        (try? YTMusic.videoId(id)).map { .song($0, start: start(in: parts)) }
    }

    /// The link's t= as 90, 90s or 1h2m3s, else 0, junk and overflow included
    private static func start(in parts: URLComponents) -> Int {
        guard let t = value("t", in: parts) else { return 0 }
        var (total, number): (UInt32, UInt32?) = (0, nil)
        for c in t.unicodeScalars {
            let unit: UInt32
            switch c {
            case "0"..."9":
                guard let next = muladd(number ?? 0, 10, c.value - 48) else { return 0 }
                number = next
                continue
            case "h": unit = 3_600
            case "m": unit = 60
            case "s": unit = 1
            default: return 0
            }
            guard let n = number, let next = muladd(n, unit, total) else { return 0 }
            (total, number) = (next, nil)
        }
        // A bare number counts as seconds
        return muladd(number ?? 0, 1, total).map(Int.init) ?? 0
    }

    private static func muladd(_ a: UInt32, _ b: UInt32, _ c: UInt32) -> UInt32? {
        let (product, over) = a.multipliedReportingOverflow(by: b)
        let (sum, carry) = product.addingReportingOverflow(c)
        return over || carry ? nil : sum
    }

    private static func valid(_ id: String) -> String? {
        try? YTMusic.youtubeId(id)
    }

    private static func value(_ name: String, in parts: URLComponents) -> String? {
        parts.queryItems?.first { $0.name == name }?.value
    }
}
