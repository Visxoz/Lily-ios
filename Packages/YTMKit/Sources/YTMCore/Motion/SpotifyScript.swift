import Foundation

/// The web player's script, read for the token's key and the queries' hashes
extension SpotifyCanvas {
    private static let pageLimit = 4 << 20
    private static let scriptURLOverlap = 256
    private static let scriptURLPrefix = Array("https://open.spotifycdn.com/cdn/build/web-player/web-player.".utf8)
    private static let jsSuffix = Array(".js".utf8)

    /// The web player's main script, as its page names it, its stylesheet of the same name comes first
    static func scriptURL(inPage html: String) -> URL? {
        scriptURL(in: Data(html.utf8)[...], isFinal: true)
    }

    /// Streams the page and stops as soon as the main script's address appears
    static func scriptURL<Chunks: AsyncSequence>(
        in chunks: Chunks, limit: Int = pageLimit
    ) async throws -> URL? where Chunks.Element == Data {
        try await MotionLookup.scan(chunks, overlap: scriptURLOverlap, limit: limit) { window, isFinal in
            scriptURL(in: window[...], isFinal: isFinal)
        }
    }

    private static func scriptURL<Bytes: RandomAccessCollection<UInt8>>(in html: Bytes, isFinal: Bool) -> URL?
    where Bytes.SubSequence == Bytes {
        var rest = html
        while let prefix = rest.firstRange(of: scriptURLPrefix) {
            let name = rest[prefix.upperBound...].prefix(while: isASCIIAlphanumeric)
            let after = rest[name.endIndex...]
            if !name.isEmpty, after.starts(with: jsSuffix) {
                let trailing = after.dropFirst(jsSuffix.count)
                let terminated = trailing.first.map(isScriptURLTerminator) ?? isFinal
                if terminated {
                    let raw = rest[prefix.lowerBound..<trailing.startIndex]
                    if let url = URL(string: String(decoding: raw, as: UTF8.self)), HTTP.isAllowed(url) {
                        return url
                    }
                }
            }
            rest = rest[name.endIndex...]
        }
        return nil
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
    }

    /// Non-identifier terminators after `.js` so `.json`, `.jsx`, `.jsm` and `.js.map` are rejected
    private static func isScriptURLTerminator(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "\""), UInt8(ascii: "'"), UInt8(ascii: "?"), UInt8(ascii: "#"),
             UInt8(ascii: ">"), UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"),
             UInt8(ascii: "\r"), UInt8(ascii: "\\"):
            true
        default:
            false
        }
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
