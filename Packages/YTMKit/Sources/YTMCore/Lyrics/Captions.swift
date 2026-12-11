import Foundation

/// A video's own captions, read as lyrics when no lyrics site knows the song.
enum Captions {
    static let source = LyricsSource.captions.credit
    private static let notSung = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "♪"))

    /// The track to read as JSON: manual over auto-generated, then the earliest of `languages`, then YouTube's order
    static func track(in player: JSON, languages: [String]) -> URL? {
        let wanted = languages.map(baseLanguage)
        return player["captions", "playerCaptionsTracklistRenderer", "captionTracks"].array.enumerated()
            .compactMap { index, track -> (rank: (Int, Int, Int), url: URL)? in
                guard let url = track["baseUrl"].string.flatMap(json3) else { return nil }
                let language = track["languageCode"].string.map(baseLanguage)
                let preference = language.flatMap { wanted.firstIndex(of: $0) } ?? wanted.count
                return ((track["kind"].string == "asr" ? 1 : 0, preference, index), url)
            }
            .min { $0.rank < $1.rank }?.url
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
        var lines: [String] = []
        var starts: [Double] = []
        for event in json["events"].array {
            guard let ms = event["tStartMs"].double else { continue }
            let text = event["segs"].array.compactMap { $0["utf8"].string }.joined()
            let line = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: notSung)
            guard !line.isEmpty, !(line.first == "[" && line.last == "]") else { continue }
            lines.append(line)
            starts.append(ms / 1000)
        }
        return lines.isEmpty ? nil : Lyrics(lines: lines, starts: starts, source: source)
    }

    private static func baseLanguage(_ code: String) -> String {
        Locale.Language(identifier: code).languageCode?.identifier ?? code
    }
}
