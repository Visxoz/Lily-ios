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
            return record[column].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Exportify escapes commas in names
        let artist = field(columns.artist).replacingOccurrences(of: "\\,", with: ",")
        let duration = Double(field(columns.milliseconds)).map { $0 / 1000 } ?? Formatting.seconds(field(columns.clock)).map { Double($0) }
        self.init(
            checking: field(columns.title), artist: artist, album: field(columns.album), duration: duration,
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
