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
    static let wanted = ["TITLE", "ARTIST", "ALBUM", "REPLAYGAIN_TRACK_GAIN"]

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
        if number.suffix(2).lowercased() == "db" { number = number.dropLast(2) }
        guard let gain = Double(number.trimmingCharacters(in: .whitespaces)), gains.contains(gain) else { return nil }
        return gain
    }

    /// The comments in `names` by upper case name, none from a block that doesn't hold together
    static func fields(_ body: UnsafeRawBufferPointer, _ names: [String]) -> [String: [String]] {
        var reader = ByteReader(body)
        var fields: [String: [String]] = [:]
        do {
            try reader.skip(length(&reader))
            let count = try length(&reader)
            for _ in 0..<min(count, maxComments) {
                let comment = try reader.take(length(&reader))
                guard let equals = comment.firstIndex(of: UInt8(ascii: "=")) else { continue }
                guard let name = fieldName(comment[..<equals], in: names) else { continue }
                keep(String(decoding: comment[(equals + 1)...], as: UTF8.self), as: name, in: &fields)
            }
        } catch {
            return [:]
        }
        return fields
    }

    /// Match ASCII without allocating a string for every unwanted comment or freeform item.
    static func fieldName(_ bytes: some Collection<UInt8>, in names: [String]) -> String? {
        names.first { name in
            name.utf8.count == bytes.count && bytes.elementsEqual(name.utf8) { byte, expected in
                ((0x61...0x7A).contains(byte) ? byte - 0x20 : byte) == expected
            }
        }
    }

    /// Trimmed, and only when something is left
    static func keep(_ text: String, as name: String, in fields: inout [String: [String]]) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty { fields[name, default: []].append(value) }
    }

    /// A JPEG or PNG by its first bytes
    static func isImage(_ head: some Collection<UInt8>) -> Bool {
        head.starts(with: [0xFF, 0xD8, 0xFF]) || head.starts(with: [0x89, 0x50, 0x4E, 0x47])
    }

    /// Vorbis comments count little endian
    private static func length(_ reader: inout ByteReader) throws -> Int {
        try Int(UInt32(littleEndian: reader.take(4).loadUnaligned(as: UInt32.self)))
    }

    private static func read(_ file: TagFile, url: URL) throws -> FileTags {
        let found = try file.isMP4 ? readMP4(file) : readFLAC(file, wanted)
        let (title, fallbackArtist): (String, String?) = found.fields["TITLE"]?.first.map { ($0, nil) }
            ?? named(url.deletingPathExtension().lastPathComponent)
        return FileTags(
            title: title, artist: found.fields["ARTIST"]?.joined(separator: ", ") ?? fallbackArtist,
            album: found.fields["ALBUM"]?.first, seconds: found.seconds, bytes: file.bytes,
            gain: found.fields["REPLAYGAIN_TRACK_GAIN"]?.first.flatMap(gain), format: found.format
        )
    }

    /// STREAMINFO first, then the other blocks
    private static func readFLAC(_ file: TagFile, _ names: [String]) throws -> Read {
        var stream: FLAC.StreamInfo?
        // Nil until the first comment block, the only one read
        var tagged: [String: [String]]?
        try walk(file) { type, body, size in
            switch type {
            case FLAC.streamInfo where stream == nil && size == 34:
                stream = try file.read(at: body, count: 34).withUnsafeBytes { try FLAC.StreamInfo($0) }
            // Type 127 is forbidden
            case let type where stream == nil || type == 0x7F:
                throw AudioFailure.damaged
            case vorbisComment where tagged == nil:
                tagged = size <= longestComments ? try file.read(at: body, count: Int(size)).withUnsafeBytes { fields($0, names) } : [:]
            // A picture and the rest are passed over unread
            default:
                break
            }
        }
        guard let stream else { throw AudioFailure.damaged }
        return (stream.duration, tagged ?? [:], kAudioFormatFLAC)
    }

    /// In the demuxer's order, any ID3v2 tag, the marker, then each block's type, where its body starts and its size
    private static func walk(_ file: TagFile, _ each: (_ type: UInt32, _ body: Int64, _ size: Int64) throws -> Void) throws {
        var offset: Int64 = 0
        var head = try file.header(at: offset)
        if head.id == FLAC.tag {
            offset = Int64(head.length) + (head.size ?? 0)
            head = try file.header(at: offset)
        }
        guard head.id == FLAC.marker else { throw AudioFailure.unsupported }
        offset += Int64(head.length)
        for _ in 0..<maxBlocks {
            let block = try file.header(at: offset)
            guard block.id < FLAC.audio, let size = block.size else { throw AudioFailure.damaged }
            let body = offset + Int64(block.length)
            try each(block.id & 0x7F, body, size)
            offset = body + size
            if block.id & 0x80 != 0 { break }
        }
    }

    /// A picture block's kind and where its JPEG or PNG lies, nil for any other image or one over `largestPicture`
    private static func image(_ file: TagFile, at body: Int64, size: Int64) throws -> (kind: UInt64, range: Range<Int64>)? {
        // shortcut: a description past the head passes the picture over, read the head in parts should taggers write long ones
        let head = try file.read(at: body, count: Int(min(size, pictureHead)))
        return try? head.withUnsafeBytes { bytes throws -> (kind: UInt64, range: Range<Int64>)? in
            var reader = ByteReader(bytes)
            let kind = try reader.uint(4)
            // The image's own bytes tell its type, so the MIME type is passed over
            try reader.skip(Int(reader.uint(4)))
            // The description, then the size and colours
            try reader.skip(Int(reader.uint(4)) + 16)
            let length = try Int64(reader.uint(4))
            let start = body + Int64(reader.offset)
            guard (4...largestPicture).contains(length), start + length <= body + size, isImage(try reader.take(4)) else { return nil }
            return (kind, start..<start + length)
        }
    }

    /// Most files have all their small headers on the first page. Seek over large artwork and media.
    struct TagFile {
        private let file: FileHandle
        private let head: Data
        let bytes: Int64

        init(_ file: FileHandle) throws {
            self.file = file
            bytes = try Int64(file.seekToEnd())
            guard bytes >= 8, let head = file.readBytes(at: 0, count: Int(min(bytes, 4_096))) else { throw AudioFailure.damaged }
            self.head = head
        }

        var isMP4: Bool { head[4..<8].elementsEqual("ftyp".utf8) }

        func header(at offset: Int64, count: Int = FLAC.maxBlockHeaderLength, _ parse: ElementWalker.HeaderReader = FLAC.header) throws -> ElementWalker.Header {
            let data = try read(at: offset, count: min(count, Int(bytes - offset)))
            guard let header = try data.withUnsafeBytes(parse) else { throw AudioFailure.damaged }
            return header
        }

        func read(at offset: Int64, count: Int) throws -> Data {
            guard offset >= 0, count >= 0, offset <= bytes - Int64(count) else { throw AudioFailure.damaged }
            let end = Int(offset) + count
            if end <= head.count { return head[Int(offset)..<end] }
            guard let data = file.readBytes(at: offset, count: count) else { throw AudioFailure.damaged }
            return data
        }
    }

    private static func withFile<T>(_ url: URL, _ body: (TagFile) throws -> T) throws -> T {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try body(TagFile(file))
    }
}

extension FileTags {
    /// Throws `AudioFailure`, `unsupported` for a file the engine won't play
    public init(reading url: URL) throws(AudioFailure) {
        do {
            self = try Self.withFile(url) { try Self.read($0, url: url) }
        } catch {
            throw error as? AudioFailure ?? .damaged
        }
    }

    /// The text of each lyrics tag in lyricsNames order, none when the file can not be read
    public static func lyrics(reading url: URL) -> [String] {
        (try? withFile(url) { file in
            let fields = try file.isMP4 ? mp4Fields(movieBox(file), lyricsNames) : readFLAC(file, lyricsNames).fields
            return lyricsNames.flatMap { fields[$0] ?? [] }
        }) ?? []
    }

    /// The front cover, else the first picture, nil without a JPEG or PNG one or for a file that won't read
    public static func picture(reading url: URL) -> Data? {
        try? withFile(url) { file in file.isMP4 ? mp4Picture(file) : flacPicture(file) }
    }

    private static func flacPicture(_ file: TagFile) -> Data? {
        // Where each lies, so only the one taken is read
        var front: Range<Int64>?
        var first: Range<Int64>?
        try? walk(file) { type, body, size in
            guard type == pictureBlock, front == nil, let found = try image(file, at: body, size: size) else { return }
            if found.kind == frontCover { front = found.range } else if first == nil { first = found.range }
        }
        guard let range = front ?? first, let data = try? file.read(at: range.lowerBound, count: range.count) else { return nil }
        // Only a cover sliced from the first page needs rebasing.
        return data.startIndex == 0 ? data : data.subdata(in: data.indices)
    }
}
