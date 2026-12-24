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
            var text = ""
            text.reserveCapacity(tracks.count * 96 + 64)
            text.append("\u{FEFF}\"Video ID\",\"Title\",\"Artist\",\"Album\",\"Duration\"\r\n")
            for track in tracks {
                // IDs stay as they are, as they can start with '-'
                Self.appendCSVField(track.id, to: &text)
                text.append(",")
                Self.appendCSVField(Self.defused(track.title), to: &text)
                text.append(",")
                Self.appendCSVField(Self.defused(track.artistNames), to: &text)
                text.append(",")
                Self.appendCSVField(Self.defused(track.album?.name ?? ""), to: &text)
                text.append(",")
                Self.appendCSVField(track.duration.map(Formatting.duration) ?? "", to: &text)
                text.append("\r\n")
            }
            return Data(text.utf8)
        case .m3u8:
            var text = ""
            text.reserveCapacity(tracks.count * 88 + 16)
            text.append("#EXTM3U\n")
            for track in tracks {
                let artists = track.artistNames
                text.append("#EXTINF:")
                text.append(String(track.duration ?? -1))
                text.append(",")
                // A line break in a name would end the entry early
                if artists.contains(where: \.isNewline) || track.title.contains(where: \.isNewline) {
                    let name = "\(artists) - \(track.title)".split(whereSeparator: \.isNewline).joined(separator: " ")
                    text.append(name)
                } else {
                    text.append(artists)
                    text.append(" - ")
                    text.append(track.title)
                }
                text.append("\n")
                text.append(track.link)
                text.append("\n")
            }
            return Data(text.utf8)
        }
    }

    private static func appendCSVField(_ value: String, to out: inout String) {
        out.append("\"")
        if value.utf8.contains(UInt8(ascii: "\"")) {
            // By scalar, as a quote and a combining mark after it are one Character
            out.append(String(value.unicodeScalars.replacing("\"".unicodeScalars, with: "\"\"".unicodeScalars)))
        } else {
            out.append(value)
        }
        out.append("\"")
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
