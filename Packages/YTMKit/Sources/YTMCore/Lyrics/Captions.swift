import Foundation

/// A video's own captions, read as lyrics when no lyrics site knows the song.
enum Captions {
    static let source = LyricsSource.captions.credit

    /// The track to read as JSON, manual over auto-generated, then the earliest of `languages`, then YouTube's order
    static func track(in player: JSON, languages: [String]) -> URL? {
        let wanted = languages.map(baseLanguage)
        var best: (rank: (Int, Int, Int), url: URL)?
        for (index, track) in player["captions", "playerCaptionsTracklistRenderer", "captionTracks"].elements.enumerated() {
            let language = track["languageCode"].string.map(baseLanguage)
            let preference = language.flatMap { wanted.firstIndex(of: $0) } ?? wanted.count
            let rank = (track["kind"].string == "asr" ? 1 : 0, preference, index)
            if let current = best, !(rank < current.rank) { continue }
            guard let url = track["baseUrl"].string.flatMap(json3) else { continue }
            best = (rank, url)
        }
        return best?.url
    }

    /// Appended as is so the signed query keeps its exact encoding, nil off the allowlist
    private static func json3(_ address: String) -> URL? {
        guard var parts = URLComponents(string: address), let query = parts.percentEncodedQuery else { return nil }
        parts.percentEncodedQuery = query + "&fmt=json3"
        return parts.url.flatMap { HTTP.isAllowed($0) ? $0 : nil }
    }

    /// Each caption a line from its start, less cues such as "[Music]" and the notes around sung lines
    static func lyrics(_ data: Data) -> Lyrics? {
        guard let json = try? JSON(data: data) else { return nil }
        let events = json["events"].elements
        var lines: [String] = []
        var starts: [Double] = []
        lines.reserveCapacity(events.count)
        starts.reserveCapacity(events.count)
        for event in events {
            guard let ms = event["tStartMs"].double else { continue }
            let segs = event["segs"].elements
            let text: String
            if segs.count == 1 {
                text = segs[0]["utf8"].string ?? ""
            } else {
                var joined = ""
                for seg in segs {
                    if let part = seg["utf8"].string { joined += part }
                }
                text = joined
            }
            guard !text.isEmpty else { continue }
            let flat = text.unicodeScalars.contains(where: isNewlineScalar)
                ? text.split(whereSeparator: \.isNewline).joined(separator: " ")
                : text
            var slice = flat[...]
            while let first = slice.first, isNotSung(first) { slice = slice.dropFirst() }
            while let last = slice.last, isNotSung(last) { slice = slice.dropLast() }
            guard !slice.isEmpty, !(slice.first == "[" && slice.last == "]") else { continue }
            lines.append(slice.startIndex == flat.startIndex && slice.endIndex == flat.endIndex ? flat : String(slice))
            starts.append(ms / 1000)
        }
        return lines.isEmpty || lines.count > Lyrics.maxLines ? nil : Lyrics(lines: lines, starts: starts, source: source)
    }

    private static func isNewlineScalar(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return (value >= 0x0A && value <= 0x0D) || value == 0x85 || value == 0x2028 || value == 0x2029
    }

    private static func isNotSung(_ character: Character) -> Bool {
        character == "♪" || character.isWhitespace
    }

    private static func baseLanguage(_ code: String) -> String {
        Locale.Language(identifier: code).languageCode?.identifier ?? code
    }
}
