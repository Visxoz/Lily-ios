import Foundation

/// A playlist as a file Lily's own importer reads back
public enum PlaylistExport: Sendable {
    case csv, m3u8

    public var fileExtension: String {
        switch self {
        case .csv: "csv"
        case .m3u8: "m3u8"
        }
    }

    /// Call it off the main actor
    public func data(of tracks: [Track]) -> Data {
        switch self {
        case .csv:
            // The mark lets Excel read it as UTF-8, the importer skips it
            var text = "\u{FEFF}" + CSV.record(["Video ID", "Title", "Artist", "Album", "Duration"])
            for track in tracks {
                // IDs stay as they are, as they can start with '-'
                text += CSV.record([
                    track.id, Self.defused(track.title), Self.defused(track.artistNames), Self.defused(track.album?.name ?? ""),
                    track.duration.map(Formatting.duration) ?? "",
                ])
            }
            return Data(text.utf8)
        case .m3u8:
            var text = "#EXTM3U\n"
            for track in tracks {
                // A line break in a name would end the entry early
                let name = "\(track.artistNames) - \(track.title)".split(whereSeparator: \.isNewline).joined(separator: " ")
                text += "#EXTINF:\(track.duration ?? -1),\(name)\n\(track.link)\n"
            }
            return Data(text.utf8)
        }
    }

    /// A leading apostrophe stops a spreadsheet running a name as a formula, one already there is kept through import
    static func defused(_ cell: String) -> String {
        startsFormula(cell) || cell.hasPrefix("'") && startsFormula(cell.dropFirst()) ? "'" + cell : cell
    }

    /// By scalar, as "\r\n" is one Character
    private static func startsFormula(_ cell: some StringProtocol) -> Bool {
        cell.unicodeScalars.first.map { "=+-@\t\r".unicodeScalars.contains($0) } ?? false
    }
}
