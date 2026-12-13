import Foundation

/// A playlist file's song, by video ID or a title and artist to search
public struct ImportRow: Hashable, Sendable {
    public let title: String
    public let artist: String
    /// Empty if none
    public let album: String
    /// Seconds, only from a column of known unit
    public let duration: Double?
    public let videoId: String?

    /// As the file has it, ID empty without one
    public var track: Track {
        Track(
            id: videoId ?? "", title: title.isEmpty ? videoId ?? "" : title,
            artists: artist.isEmpty ? [] : [ArtistRef(id: nil, name: artist)], duration: duration.map { Int($0.rounded()) }
        )
    }

    /// YouTube's playlist limit
    public static let maxRows = 5000
    /// Longer is junk, kept out of searches
    static let maxField = 500

    /// Rows under the first header naming a video ID or title and artist, `cut` past `maxRows`
    public static func rows(in data: Data) -> (rows: [ImportRow], cut: Bool) {
        var columns: Columns?, before = 0, rows: [ImportRow] = [], cut = false
        rows.reserveCapacity(min(256, maxRows))
        let whole = CSV.forEachRecord(in: data) { record in
            guard let found = columns else {
                // Older Takeout files put playlist details above the header
                columns = Columns(record)
                before += 1
                return columns != nil || before < 20
            }
            guard let row = ImportRow(record, found) else { return true }
            guard rows.count < maxRows else {
                cut = true
                return false
            }
            rows.append(row)
            return true
        }
        // A record too wide means not a playlist file
        return whole ? (rows, cut) : ([], false)
    }

    /// An M3U playlist's entries, or with `m3u` false one "Artist - Title" per line, `cut` past `maxRows`
    public static func lines(in data: Data, m3u: Bool) -> (rows: [ImportRow], cut: Bool) {
        // Plain M3U files are often in Windows' Western encoding
        let text = CSV.utf16(data) ?? String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
            ?? String(decoding: data, as: UTF8.self)
        var rows: [ImportRow] = [], info: (seconds: Double?, name: String)?
        rows.reserveCapacity(min(256, maxRows))
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = Self.trimBlank(raw)
            if m3u, line.hasPrefix("#") {
                if line.hasPrefix("#EXTINF:") { info = extinf(line.dropFirst(8)) }
                continue
            }
            guard !line.isEmpty else { continue }
            let id: String? = if m3u, case .song(let linked, _)? = LinkDestination(substring: line) { linked } else { nil }
            // An ID alone is shown as itself, rather than as its link
            let name = !m3u ? String(line) : info?.name ?? (id == nil ? fileName(line) : "")
            let seconds = info?.seconds
            info = nil
            let dash = name.range(of: " - ")
            let (artist, title) = dash.map { (Self.trimBlank(name[..<$0.lowerBound]), Self.trimBlank(name[$0.upperBound...])) }
                ?? (""[...], Self.trimBlank(name[...]))
            guard let row = ImportRow(
                checking: String(title), artist: String(artist), album: "",
                duration: seconds, videoId: id
            ) else { continue }
            guard rows.count < maxRows else { return (rows, true) }
            rows.append(row)
        }
        return (rows, false)
    }

    private static func trimBlank(_ text: Substring) -> Substring {
        var slice = text
        while let first = slice.first, first.isWhitespace || first == "\u{FEFF}" { slice = slice.dropFirst() }
        while let last = slice.last, last.isWhitespace || last == "\u{FEFF}" { slice = slice.dropLast() }
        return slice
    }

    private static func trimWhitespace(_ text: String) -> String {
        var slice = text[...]
        while let first = slice.first, first.isWhitespace || first.isNewline { slice = slice.dropFirst() }
        while let last = slice.last, last.isWhitespace || last.isNewline { slice = slice.dropLast() }
        return slice.startIndex == text.startIndex && slice.endIndex == text.endIndex ? text : String(slice)
    }

    /// `#EXTINF:` then the length, any attributes, a comma and the name
    private static func extinf(_ body: Substring) -> (seconds: Double?, name: String) {
        let comma = body.firstIndex(of: ",")
        let length = body[..<(comma ?? body.endIndex)].prefix { !$0.isWhitespace }
        return (Double(length), comma.map { String(body[body.index(after: $0)...]) } ?? "")
    }

    /// "Artist - Title.mp3" from a path or file link
    private static func fileName(_ line: Substring) -> String {
        let path: Substring
        if line.contains("://"), let decoded = line.removingPercentEncoding {
            path = decoded[...]
        } else {
            path = line
        }
        let file = path.split { $0 == "/" || $0 == "\\" }.last ?? path
        guard let dot = file.lastIndex(of: "."), file.distance(from: dot, to: file.endIndex) <= 5 else { return String(file) }
        return String(file[..<dot])
    }

    init(title: String, artist: String, album: String = "", duration: Double? = nil, videoId: String? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.videoId = videoId
    }

    /// Nil without an ID or title and artist, or with an overlong field
    init?(checking title: String, artist: String, album: String, duration: Double?, videoId: String?) {
        guard videoId != nil || !(title.isEmpty || artist.isEmpty),
              [title, artist, album].allSatisfy({ $0.utf8.count <= Self.maxField })
        else { return nil }
        // Under a day, so a junk length can't overflow
        self.init(title: title, artist: artist, album: album, duration: duration.flatMap { $0 > 0 && $0 < 86_400 ? $0 : nil }, videoId: videoId)
    }

    /// A song file's, nil unless it can be searched with its length, as one without matches by name alone
    public static func file(title: String, artist: String, album: String, duration: Double) -> ImportRow? {
        ImportRow(checking: title, artist: artist, album: album, duration: duration, videoId: nil).flatMap { $0.duration == nil ? nil : $0 }
    }

    private init?(_ record: [String], _ columns: Columns) {
        func field(_ column: Int?) -> String {
            guard let column, column < record.count else { return "" }
            return Self.trimWhitespace(record[column])
        }
        // Undoes PlaylistExport's defusing, so Lily's own export reads back as it was
        func name(_ column: Int?) -> String {
            let cell = field(column)
            guard cell.hasPrefix("'") else { return cell }
            let rest = String(cell.dropFirst())
            return PlaylistExport.defused(rest) == cell ? Self.trimWhitespace(rest) : cell
        }
        // Exportify escapes commas in names
        let rawArtist = name(columns.artist)
        let artist = rawArtist.contains("\\,") ? rawArtist.replacing("\\,", with: ",") : rawArtist
        let duration = Double(field(columns.milliseconds)).map { $0 / 1000 } ?? Formatting.seconds(field(columns.clock)).map { Double($0) }
        self.init(
            checking: name(columns.title), artist: artist, album: name(columns.album), duration: duration,
            videoId: try? YTMusic.videoId(field(columns.videoId))
        )
    }

    /// Each field's column, by name in any case
    private struct Columns {
        var videoId, title, artist, album, milliseconds, clock: Int?

        init?(_ header: [String]) {
            let keys = header.map { $0.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) } }
            func column(_ names: Set<String>) -> Int? { keys.firstIndex(where: names.contains) }
            videoId = column(["videoid"])
            title = column(["trackname", "tracktitle", "title", "songtitle", "songname", "song", "name", "track"])
            artist = column(["artistnames", "artistname", "artistname1", "artist", "artists", "songartist"])
            album = column(["albumname", "album", "albumtitle"])
            milliseconds = column(["trackdurationms", "durationms", "lengthms"])
            clock = column(["duration", "length", "time"])
            guard videoId != nil || (title != nil && artist != nil) else { return nil }
        }
    }
}
