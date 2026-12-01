import Foundation

/// A `.flac` file's STREAMINFO and Vorbis comments, read from the metadata at its head alone
public struct FLACTags: Sendable, Equatable {
    /// TITLE, else the file's name
    public let title: String
    /// Every ARTIST joined as playlist files join several
    public let artist: String?
    public let album: String?
    /// Nil when STREAMINFO doesn't count the samples
    public let seconds: Double?
    /// The whole file's
    public let bytes: Int64
    /// REPLAYGAIN_TRACK_GAIN in dB
    public let gain: Double?

    /// A larger comment block is taken as no tags
    static let longestComments = 1 << 20
    static let maxComments = 1_000
    /// Real files hold a handful, so endless padding ends the walk
    static let maxBlocks = 128
    private static let vorbisComment: UInt32 = 4
    /// Well past any real gain
    private static let gains = -30.0...30.0
    private static let wanted: Set = ["TITLE", "ARTIST", "ALBUM", "REPLAYGAIN_TRACK_GAIN"]

    /// The artist then the title, split on the first spaced dash, else the whole name the title
    public static func named(_ name: String) -> (title: String, artist: String?) {
        guard let dash = name.range(of: " - ") else { return (name, nil) }
        let artist = name[..<dash.lowerBound].trimmingCharacters(in: .whitespaces)
        let title = name[dash.upperBound...].trimmingCharacters(in: .whitespaces)
        return artist.isEmpty || title.isEmpty ? (name, nil) : (title, artist)
    }

    /// In dB, with or without the unit
    static func gain(_ text: String) -> Double? {
        var number = Substring(text)
        if number.lowercased().hasSuffix("db") { number = number.dropLast(2) }
        guard let gain = Double(number.trimmingCharacters(in: .whitespaces)), gains.contains(gain) else { return nil }
        return gain
    }

    /// The wanted comments by upper case name, none from a block that doesn't hold together
    static func fields(_ body: UnsafeRawBufferPointer) -> [String: [String]] {
        var reader = ByteReader(body)
        var fields: [String: [String]] = [:]
        do {
            try reader.skip(length(&reader))
            let count = try length(&reader)
            for _ in 0..<min(count, maxComments) {
                let comment = try reader.take(length(&reader))
                guard let equals = comment.firstIndex(of: UInt8(ascii: "=")) else { continue }
                // ASCII alone, as Unicode's upper case makes other names into these
                let name = String(decoding: comment[..<equals].map { (0x61...0x7A).contains($0) ? $0 - 0x20 : $0 }, as: UTF8.self)
                guard wanted.contains(name) else { continue }
                let value = String(decoding: comment[(equals + 1)...], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { fields[name, default: []].append(value) }
            }
        } catch {
            return [:]
        }
        return fields
    }

    /// Vorbis comments count little endian
    private static func length(_ reader: inout ByteReader) throws -> Int {
        try Int(reader.take(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
    }

    /// In the demuxer's order, any ID3v2 tag, the marker, STREAMINFO first, then the other blocks
    private static func read(_ file: FileHandle, name: String) throws -> FLACTags {
        let bytes = try Int64(file.seekToEnd())
        var offset: Int64 = 0
        var head = try header(file, at: offset)
        if head.id == FLAC.tag {
            offset = Int64(head.length) + (head.size ?? 0)
            head = try header(file, at: offset)
        }
        guard head.id == FLAC.marker else { throw AudioFailure.unsupported }
        offset += Int64(head.length)
        var stream: FLAC.StreamInfo?
        // Nil until the first comment block, the only one read
        var tagged: [String: [String]]?
        for _ in 0..<maxBlocks {
            let block = try header(file, at: offset)
            guard block.id < FLAC.audio, let size = block.size else { throw AudioFailure.damaged }
            let body = offset + Int64(block.length)
            switch block.id & 0x7F {
            case FLAC.streamInfo where stream == nil && size == 34:
                stream = try read(file, at: body, count: 34).withUnsafeBytes { try FLAC.StreamInfo($0) }
            // Type 127 is forbidden
            case let type where stream == nil || type == 0x7F:
                throw AudioFailure.damaged
            case vorbisComment where tagged == nil:
                tagged = size <= longestComments ? try read(file, at: body, count: Int(size)).withUnsafeBytes(fields) : [:]
            // A picture and the rest are passed over unread
            default:
                break
            }
            offset = body + size
            if block.id & 0x80 != 0 { break }
        }
        guard let stream else { throw AudioFailure.damaged }
        let comments = tagged ?? [:]
        let title = comments["TITLE"]?.first
        let artists = comments["ARTIST"] ?? []
        let fallback = named(name)
        return FLACTags(
            title: title ?? fallback.title, artist: artists.isEmpty ? (title == nil ? fallback.artist : nil) : artists.joined(separator: ", "),
            album: comments["ALBUM"]?.first, seconds: stream.duration, bytes: bytes,
            gain: comments["REPLAYGAIN_TRACK_GAIN"]?.first.flatMap(gain)
        )
    }

    private static func header(_ file: FileHandle, at offset: Int64) throws -> ElementWalker.Header {
        try file.seek(toOffset: UInt64(offset))
        guard let header = try (file.read(upToCount: FLAC.maxBlockHeaderLength) ?? Data()).withUnsafeBytes(FLAC.header) else {
            throw AudioFailure.damaged
        }
        return header
    }

    private static func read(_ file: FileHandle, at offset: Int64, count: Int) throws -> Data {
        try file.seek(toOffset: UInt64(offset))
        guard let data = try file.read(upToCount: count), data.count == count else { throw AudioFailure.damaged }
        return data
    }
}

extension FLACTags {
    /// Throws `AudioFailure`, `unsupported` for a file the engine won't play
    public init(reading url: URL) throws {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            self = try Self.read(file, name: url.deletingPathExtension().lastPathComponent)
        } catch {
            throw error as? AudioFailure ?? .damaged
        }
    }
}
