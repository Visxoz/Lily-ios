import Foundation

/// The web player's script, read for the token's key and the queries' hashes
extension SpotifyCanvas {
    /// The web player's main script, as its page names it; its stylesheet of the same name comes first.
    static func scriptURL(inPage html: String) -> URL? {
        let prefix = "https://open.spotifycdn.com/cdn/build/web-player/web-player."
        var rest = html[...]
        while let start = rest.range(of: prefix)?.upperBound {
            let name = rest[start...].prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }
            if !name.isEmpty, rest[name.endIndex...].hasPrefix(".js") { return URL(string: prefix + name + ".js") }
            rest = rest[name.endIndex...]
        }
        return nil
    }

    /// The newest of the script's `{secret:'…',version:N}` keys and its queries' hashes, read from its bytes in place
    static func config(inScript script: Data) -> Config? {
        var best: (version: Int, secret: String)?
        var rest = script[...]
        let field = Array("secret:".utf8)
        let tag = Array(",version:".utf8)
        while let marker = rest.firstRange(of: field) {
            rest = rest[marker.upperBound...]
            // Most are a variable's name, not a literal.
            guard let quote = rest.first, quote == UInt8(ascii: "'") || quote == UInt8(ascii: "\"") else { continue }
            var secret: [UInt8] = []
            var index = rest.startIndex + 1
            while index < rest.endIndex, rest[index] != quote {
                // An escaped character is taken as it is.
                if rest[index] == UInt8(ascii: "\\") { index += 1 }
                if index < rest.endIndex { secret.append(rest[index]) }
                index += 1
            }
            guard index < rest.endIndex else { break }
            rest = rest[(index + 1)...]
            guard rest.starts(with: tag) else { continue }
            let digits = rest.dropFirst(tag.count).prefix { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
            if let version = Int(String(decoding: digits, as: UTF8.self)), version > best?.version ?? .min {
                best = (version, String(decoding: secret, as: UTF8.self))
            }
        }
        guard let best, let search = queryHash("searchSuggestions", in: script) else { return nil }
        return Config(
            version: best.version, secret: best.secret, search: search, library: queryHash("libraryV3", in: script),
            playlist: queryHash("fetchPlaylistContents", in: script), liked: queryHash("fetchLibraryTracks", in: script)
        )
    }

    /// Only a whole lowercase hash
    private static func queryHash(_ operation: String, in script: Data) -> String? {
        guard let start = script.firstRange(of: Array(#""\#(operation)","query",""#.utf8))?.upperBound else { return nil }
        let hash = script[start...].prefix(65)
        let isHex = { (byte: UInt8) in
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
        }
        guard hash.count == 65, hash.last == UInt8(ascii: "\""), hash.dropLast().allSatisfy(isHex) else { return nil }
        return String(decoding: hash.dropLast(), as: UTF8.self)
    }
}
