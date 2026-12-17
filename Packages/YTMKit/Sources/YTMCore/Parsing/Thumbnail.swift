import Foundation

/// googleusercontent and ggpht artwork renders at any size named in its URL, so one stored URL serves a row, a card
/// and Now Playing alike
enum Thumbnail {
    /// Edges in pixels that parsers store thumbnails at.
    static let row = 120
    static let card = 240
    static let header = 544

    /// Quality 80 cuts wire bytes ~40% at high edges with faster ImageIO decode and no visible loss
    static let quality = 80

    private static let googleUserContent = Array("googleusercontent.com".utf8)
    private static let ggpht = Array("ggpht.com".utf8)

    static func normalised(_ url: String) -> String {
        url.hasPrefix("//") ? "https:" + url : url
    }

    /// Index of the trailing `=...` FIFE parameter suffix on a resizable Google host, ignoring query strings
    static func fifeIndex(in url: String) -> String.Index? {
        let utf8 = url.utf8
        // Fast-path reject URLs without a trailing `=` parameter suffix before inspecting the host
        var eq: String.Index?
        var cursor = utf8.endIndex
        while cursor > utf8.startIndex {
            utf8.formIndex(before: &cursor)
            let byte = utf8[cursor]
            if byte == UInt8(ascii: "=") {
                eq = cursor
                break
            }
            if byte == UInt8(ascii: "/") || byte == UInt8(ascii: "?") || byte == UInt8(ascii: "#") {
                return nil
            }
        }
        guard let eq, utf8.index(after: eq) < utf8.endIndex else { return nil }
        guard let (host, authorityEnd) = authority(in: utf8, before: eq),
              authorityEnd < eq,
              utf8[authorityEnd] == UInt8(ascii: "/"),
              isResizableHostSlice(host)
        else { return nil }
        var scan = authorityEnd
        while scan < eq {
            let byte = utf8[scan]
            if byte == UInt8(ascii: "?") || byte == UInt8(ascii: "#") { return nil }
            utf8.formIndex(after: &scan)
        }
        return eq
    }

    /// True when the FIFE suffix at `eq` names differing `w<W>-h<H>` dimensions
    static func isWide(normalised: String, eq: String.Index) -> Bool {
        let utf8 = normalised.utf8
        var cursor = utf8.index(after: eq)
        guard let width = parseDimension(utf8, from: &cursor, prefix: UInt8(ascii: "w")),
              cursor < utf8.endIndex, utf8[cursor] == UInt8(ascii: "-")
        else { return false }
        utf8.formIndex(after: &cursor)
        guard let height = parseDimension(utf8, from: &cursor, prefix: UInt8(ascii: "h")) else { return false }
        return width != height
    }

    /// Rewrites `=w...` and `=s...` FIFE URLs on Google hosts to `edge` at quality 80, keeping `-c` or `-p` crops
    static func resized(_ url: String, edge: Int) -> String {
        let url = normalised(url)
        guard let eq = fifeIndex(in: url) else { return url }
        return resized(normalised: url, eq: eq, edge: edge)
    }

    /// Rewrites `=w...` and `=s...` using a pre-resolved `eq` index so callers resolve FIFE once
    static func resized(normalised: String, eq: String.Index, edge: Int) -> String {
        let utf8 = normalised.utf8
        let start = utf8.index(after: eq)
        guard start < utf8.endIndex else { return normalised }
        let first = utf8[start]
        guard first == UInt8(ascii: "w") || first == UInt8(ascii: "s") else { return normalised }
        let second = utf8.index(after: start)
        guard second < utf8.endIndex, utf8[second] >= UInt8(ascii: "0"), utf8[second] <= UInt8(ascii: "9") else {
            return normalised
        }
        let crop = cropFlag(in: utf8, from: start, squareShorthand: first == UInt8(ascii: "s"))
        let suffix = switch crop {
        case .smart: "=w\(edge)-h\(edge)-p-l\(quality)-rj"
        case .centre: "=w\(edge)-h\(edge)-c-l\(quality)-rj"
        case .none: "=w\(edge)-h\(edge)-l\(quality)-rj"
        }
        return "\(normalised[..<eq])\(suffix)"
    }

    /// Square portrait for an artist avatar or banner, smart cropping wide banners so faces stay centred
    static func portrait(_ url: String) -> String {
        let normalised = normalised(url)
        guard let eq = fifeIndex(in: normalised) else { return normalised }
        if isWide(normalised: normalised, eq: eq) {
            return cropped(normalised: normalised, eq: eq, width: card, height: card)
        }
        return resized(normalised: normalised, eq: eq, edge: card)
    }

    /// Portrait URL checked against the host allowlist before anything stores or fetches it
    static func allowedPortrait(_ url: String) -> String? {
        let resolved = portrait(url)
        guard let parsed = URL(string: resolved), HTTP.isAllowed(parsed) else { return nil }
        return resolved
    }

    /// Rewrites a FIFE URL to a server-side face-aware crop using a pre-resolved `eq` index
    static func cropped(normalised: String, eq: String.Index, width: Int, height: Int) -> String {
        let utf8 = normalised.utf8
        let start = utf8.index(after: eq)
        guard start < utf8.endIndex else { return normalised }
        let first = utf8[start]
        guard first == UInt8(ascii: "w") || first == UInt8(ascii: "h") || first == UInt8(ascii: "s") else {
            return normalised
        }
        let second = utf8.index(after: start)
        guard second < utf8.endIndex, utf8[second] >= UInt8(ascii: "0"), utf8[second] <= UInt8(ascii: "9") else {
            return normalised
        }
        return "\(normalised[..<eq])=w\(width)-h\(height)-p-l\(quality)-rj"
    }

    /// Normalises `//` and strips the FIFE size suffix on Google hosts so every size variant shares one key
    static func canonicalKey(_ url: String) -> String {
        let url = normalised(url)
        guard let eq = fifeIndex(in: url) else { return url }
        return String(url[..<eq])
    }

    /// Of a `thumbnails` array, the smallest raw URL at least `edge` wide, else the largest
    static func bestURL(in thumbnails: JSON, edge: Int) -> String? {
        var smallestFitting: (width: Int, url: String)?
        var largest: (width: Int, url: String)?
        for thumbnail in thumbnails.elements {
            guard let url = thumbnail["url"].string else { continue }
            let width = thumbnail["width"].int ?? 0
            if width >= edge, width < smallestFitting?.width ?? .max { smallestFitting = (width, url) }
            if width > largest?.width ?? -1 { largest = (width, url) }
        }
        return (smallestFitting ?? largest)?.url
    }

    /// Of a `thumbnails` array (`[{url, width, height}]`), the smallest at least `edge` wide, else the largest, sized
    /// to `edge`.
    static func pick(_ thumbnails: JSON, edge: Int) -> String? {
        bestURL(in: thumbnails, edge: edge).map { resized($0, edge: edge) }
    }

    static func list(in renderer: JSON) -> JSON {
        let wrapper = renderer.first("thumbnailRenderer", "thumbnail")
        return wrapper.first("musicThumbnailRenderer", "croppedSquareThumbnailRenderer")["thumbnail", "thumbnails"]
    }

    /// Extracts the host UTF-8 slice and authority end from an absolute or `//` URL without constructing `URL`
    private static func authority(
        in utf8: String.UTF8View, before end: String.Index
    ) -> (host: Substring.UTF8View, end: String.Index)? {
        var cursor = utf8.startIndex
        guard cursor < end else { return nil }
        let first = utf8[cursor]
        if first == UInt8(ascii: "/") {
            let second = utf8.index(after: cursor)
            guard second < end, utf8[second] == UInt8(ascii: "/") else { return nil }
            cursor = utf8.index(after: second)
        } else {
            guard (first >= UInt8(ascii: "a") && first <= UInt8(ascii: "z"))
                || (first >= UInt8(ascii: "A") && first <= UInt8(ascii: "Z"))
            else { return nil }
            utf8.formIndex(after: &cursor)
            while cursor < end {
                let byte = utf8[cursor]
                if byte == UInt8(ascii: ":") { break }
                let valid = (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                    || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
                    || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                    || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".")
                guard valid else { return nil }
                utf8.formIndex(after: &cursor)
            }
            guard cursor < end, utf8[cursor] == UInt8(ascii: ":") else { return nil }
            utf8.formIndex(after: &cursor)
            guard cursor < end, utf8[cursor] == UInt8(ascii: "/") else { return nil }
            utf8.formIndex(after: &cursor)
            guard cursor < end, utf8[cursor] == UInt8(ascii: "/") else { return nil }
            utf8.formIndex(after: &cursor)
        }
        let authorityStart = cursor
        var authorityEnd = cursor
        while authorityEnd < end {
            let byte = utf8[authorityEnd]
            if byte == UInt8(ascii: "/") || byte == UInt8(ascii: "?") || byte == UInt8(ascii: "#") { break }
            utf8.formIndex(after: &authorityEnd)
        }
        var hostStart = authorityStart
        var hostEnd = authorityEnd
        var scan = authorityStart
        while scan < authorityEnd {
            let byte = utf8[scan]
            if byte == UInt8(ascii: "@") {
                hostStart = utf8.index(after: scan)
                hostEnd = authorityEnd
            } else if byte == UInt8(ascii: ":"), hostEnd == authorityEnd {
                hostEnd = scan
            }
            utf8.formIndex(after: &scan)
        }
        guard hostStart < hostEnd else { return nil }
        return (utf8[hostStart..<hostEnd], authorityEnd)
    }

    private static func isResizableHostSlice(_ host: Substring.UTF8View) -> Bool {
        hostMatches(host, domain: googleUserContent) || hostMatches(host, domain: ggpht)
    }

    /// Case-insensitive ASCII match for `domain` or a subdomain without allocating lowercased copies
    private static func hostMatches(_ host: Substring.UTF8View, domain: [UInt8]) -> Bool {
        let hostCount = host.count
        let domainCount = domain.count
        guard hostCount >= domainCount else { return false }
        var hostIndex = host.endIndex
        var domainIndex = domainCount
        while domainIndex > 0 {
            host.formIndex(before: &hostIndex)
            domainIndex -= 1
            var byte = host[hostIndex]
            if byte >= UInt8(ascii: "A"), byte <= UInt8(ascii: "Z") { byte += 32 }
            guard byte == domain[domainIndex] else { return false }
        }
        if hostCount == domainCount { return true }
        host.formIndex(before: &hostIndex)
        return hostIndex > host.startIndex && host[hostIndex] == UInt8(ascii: ".")
    }

    private static func parseDimension(_ utf8: String.UTF8View, from cursor: inout String.Index, prefix: UInt8) -> Int? {
        guard cursor < utf8.endIndex, utf8[cursor] == prefix else { return nil }
        utf8.formIndex(after: &cursor)
        let digitsStart = cursor
        var value = 0
        while cursor < utf8.endIndex {
            let byte = utf8[cursor]
            if byte == UInt8(ascii: "-") { break }
            guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
            let (multiplied, overflow1) = value.multipliedReportingOverflow(by: 10)
            let (added, overflow2) = multiplied.addingReportingOverflow(Int(byte - UInt8(ascii: "0")))
            guard !overflow1, !overflow2 else { return nil }
            value = added
            utf8.formIndex(after: &cursor)
        }
        return cursor > digitsStart ? value : nil
    }

    private enum CropFlag {
        case none
        case centre
        case smart
    }

    private static func cropFlag(in utf8: String.UTF8View, from start: String.Index, squareShorthand: Bool) -> CropFlag {
        var found = squareShorthand ? CropFlag.centre : .none
        var cursor = start
        while cursor < utf8.endIndex {
            let tokenStart = cursor
            while cursor < utf8.endIndex, utf8[cursor] != UInt8(ascii: "-") {
                utf8.formIndex(after: &cursor)
            }
            if utf8.index(after: tokenStart) == cursor {
                let token = utf8[tokenStart]
                if token == UInt8(ascii: "p") { return .smart }
                if token == UInt8(ascii: "c") { found = .centre }
            }
            if cursor < utf8.endIndex { utf8.formIndex(after: &cursor) }
        }
        return found
    }
}
