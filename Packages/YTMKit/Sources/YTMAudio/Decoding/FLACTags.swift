import AudioToolbox
import Foundation

/// A `.flac` file's STREAMINFO and Vorbis comments, read from the metadata at its head alone, or an `.m4a` file's
/// movie, its tags under FLAC's names
public struct FileTags: Sendable, Equatable {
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
    /// The codec, FLAC, ALAC or AAC
    public let format: AudioFormatID

    /// What a file's own reader gives, the comments under FLAC's names
    typealias Read = (seconds: Double?, fields: [String: [String]], format: AudioFormatID)

    /// A larger comment block is taken as no tags
    static let longestComments = 1 << 20
    static let maxComments = 1_000
    /// Real files hold a handful, so endless padding ends the walk
    static let maxBlocks = 128
    private static let vorbisComment: UInt32 = 4
    private static let pictureBlock: UInt32 = 6
    private static let frontCover: UInt64 = 3
    /// A larger picture is passed over, as covers run to a few MB
    static let largestPicture: Int64 = 8 << 20
    /// Enough for a picture block's fields before its image
    private static let pictureHead: Int64 = 4_096
    /// Well past any real gain
    private static let gains = -30.0...30.0
    /// Names taggers give lyrics, likeliest timed first
    static let lyricsNames = ["LYRICS", "UNSYNCEDLYRICS", "UNSYNCED LYRICS"]
    static let lyricsWanted = Set(lyricsNames)
    static let wanted: Set = ["TITLE", "ARTIST", "ALBUM", "REPLAYGAIN_TRACK_GAIN"]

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

    /// The comments in `names` by upper case name, none from a block that doesn't hold together
    static func fields(_ body: UnsafeRawBufferPointer, _ names: Set<String>) -> [String: [String]] {
        var reader = ByteReader(body)
        var fields: [String: [String]] = [:]
        do {
            try reader.skip(length(&reader))
            let count = try length(&reader)
            for _ in 0..<min(count, maxComments) {
                let comment = try reader.take(length(&reader))
                guard let equals = comment.firstIndex(of: UInt8(ascii: "=")) else { continue }
                let name = upper(comment[..<equals])
                guard names.contains(name) else { continue }
                keep(comment[(equals + 1)...], as: name, in: &fields)
            }
        } catch {
            return [:]
        }
        return fields
    }

    /// ASCII alone, as Unicode's upper case makes other names into these
    static func upper(_ name: some Sequence<UInt8>) -> String {
        String(decoding: name.map { (0x61...0x7A).contains($0) ? $0 - 0x20 : $0 }, as: UTF8.self)
    }

    /// Trimmed, and only when something is left
    static func keep(_ value: some Collection<UInt8>, as name: String, in fields: inout [String: [String]]) {
        let value = String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty { fields[name, default: []].append(value) }
    }

    /// A JPEG or PNG by its first bytes
    static func isImage(_ head: some Collection<UInt8>) -> Bool {
        head.starts(with: [0xFF, 0xD8, 0xFF]) || head.starts(with: [0x89, 0x50, 0x4E, 0x47])
    }

    /// Vorbis comments count little endian
    private static func length(_ reader: inout ByteReader) throws -> Int {
        try Int(reader.take(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
    }

    private static func read(_ file: FileHandle, name: String) throws -> FileTags {
        let bytes = try Int64(file.seekToEnd())
        let found = try isMP4(file) ? readMP4(file, bytes: bytes) : readFLAC(file, wanted)
        let title = found.fields["TITLE"]?.first
        let artists = found.fields["ARTIST"] ?? []
        let fallback = named(name)
        return FileTags(
            title: title ?? fallback.title, artist: artists.isEmpty ? (title == nil ? fallback.artist : nil) : artists.joined(separator: ", "),
            album: found.fields["ALBUM"]?.first, seconds: found.seconds, bytes: bytes,
            gain: found.fields["REPLAYGAIN_TRACK_GAIN"]?.first.flatMap(gain), format: found.format
        )
    }

    /// STREAMINFO first, then the other blocks
    private static func readFLAC(_ file: FileHandle, _ names: Set<String>) throws -> Read {
        var stream: FLAC.StreamInfo?
        // Nil until the first comment block, the only one read
        var tagged: [String: [String]]?
        try walk(file) { type, body, size in
            switch type {
            case FLAC.streamInfo where stream == nil && size == 34:
                stream = try read(file, at: body, count: 34).withUnsafeBytes { try FLAC.StreamInfo($0) }
            // Type 127 is forbidden
            case let type where stream == nil || type == 0x7F:
                throw AudioFailure.damaged
            case vorbisComment where tagged == nil:
                tagged = size <= longestComments ? try read(file, at: body, count: Int(size)).withUnsafeBytes { fields($0, names) } : [:]
            // A picture and the rest are passed over unread
            default:
                break
            }
        }
        guard let stream else { throw AudioFailure.damaged }
        return (stream.duration, tagged ?? [:], kAudioFormatFLAC)
    }

    /// In the demuxer's order, any ID3v2 tag, the marker, then each block's type, where its body starts and its size
    private static func walk(_ file: FileHandle, _ each: (_ type: UInt32, _ body: Int64, _ size: Int64) throws -> Void) throws {
        var offset: Int64 = 0
        var head = try header(file, at: offset)
        if head.id == FLAC.tag {
            offset = Int64(head.length) + (head.size ?? 0)
            head = try header(file, at: offset)
        }
        guard head.id == FLAC.marker else { throw AudioFailure.unsupported }
        offset += Int64(head.length)
        for _ in 0..<maxBlocks {
            let block = try header(file, at: offset)
            guard block.id < FLAC.audio, let size = block.size else { throw AudioFailure.damaged }
            let body = offset + Int64(block.length)
            try each(block.id & 0x7F, body, size)
            offset = body + size
            if block.id & 0x80 != 0 { break }
        }
    }

    /// A picture block's kind and where its JPEG or PNG lies, nil for any other image or one over `largestPicture`
    private static func image(_ file: FileHandle, at body: Int64, size: Int64) throws -> (kind: UInt64, range: Range<Int64>)? {
        // shortcut: a description past the head passes the picture over, read the head in parts should taggers write long ones
        let head = try read(file, at: body, count: Int(min(size, pictureHead)))
        return try? head.withUnsafeBytes { bytes throws -> (kind: UInt64, range: Range<Int64>)? in
            var reader = ByteReader(bytes)
            let kind = try reader.uint(4)
            // The image's own bytes tell its type, so the MIME type is passed over
            try reader.skip(Int(reader.uint(4)))
            // The description, then the size and colours
            try reader.skip(Int(reader.uint(4)) + 16)
            let length = try Int64(reader.uint(4))
            let start = body + Int64(reader.offset)
            let magic = try reader.take(4)
            guard length <= largestPicture, start + length <= body + size, isImage(magic) else { return nil }
            return (kind, start..<start + length)
        }
    }

    static func header(
        _ file: FileHandle, at offset: Int64, count: Int = FLAC.maxBlockHeaderLength, _ parse: ElementWalker.HeaderReader = FLAC.header
    ) throws -> ElementWalker.Header {
        try file.seek(toOffset: UInt64(offset))
        guard let header = try (file.read(upToCount: count) ?? Data()).withUnsafeBytes(parse) else {
            throw AudioFailure.damaged
        }
        return header
    }

    static func read(_ file: FileHandle, at offset: Int64, count: Int) throws -> Data {
        try file.seek(toOffset: UInt64(offset))
        guard let data = try file.read(upToCount: count), data.count == count else { throw AudioFailure.damaged }
        return data
    }
}

extension FileTags {
    /// Throws `AudioFailure`, `unsupported` for a file the engine won't play
    public init(reading url: URL) throws(AudioFailure) {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            self = try Self.read(file, name: url.deletingPathExtension().lastPathComponent)
        } catch {
            throw error as? AudioFailure ?? .damaged
        }
    }

    /// The text of each lyrics tag in lyricsNames order, none when the file can not be read
    public static func lyrics(reading url: URL) -> [String] {
        guard let file = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? file.close() }
        guard let fields = try? (isMP4(file) ? mp4Fields(movieBox(file, bytes: Int64(file.seekToEnd())), lyricsWanted) : readFLAC(file, lyricsWanted).fields) else { return [] }
        return lyricsNames.flatMap { fields[$0] ?? [] }
    }

    /// The front cover, else the first picture, nil without a JPEG or PNG one or for a file that won't read
    public static func picture(reading url: URL) -> Data? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        if (try? isMP4(file)) == true { return mp4Picture(file) }
        // Where each lies, so only the one taken is read
        var front: Range<Int64>?
        var first: Range<Int64>?
        try? walk(file) { type, body, size in
            guard type == pictureBlock, front == nil, let found = try image(file, at: body, size: size) else { return }
            if found.kind == frontCover { front = found.range } else if first == nil { first = found.range }
        }
        guard let range = front ?? first else { return nil }
        return try? read(file, at: range.lowerBound, count: range.count)
    }
}
