import Foundation

/// An `.m4a` file's length, tags and cover, from its movie read whole by seeking to it
extension FileTags {
    /// Real files lead with a few boxes, so endless free boxes end the walk
    static let maxBoxes = 64

    static func isMP4(_ file: FileHandle) throws -> Bool {
        try read(file, at: 0, count: 8).dropFirst(4).elementsEqual("ftyp".utf8)
    }

    /// Listed as playback lists it, so only a file the engine plays and holds whole is taken
    static func readMP4(_ file: FileHandle, bytes: Int64) throws -> Read {
        let movie = try movieBox(file, bytes: bytes)
        let source = MP4Demuxer()
        try movie.withUnsafeBytes { try source.parse($0) }
        let packets = source.packets
        // A fragmented file's packets lie in fragments, so it lists none here
        guard let format = source.format, packets.count > 0 else { throw AudioFailure.unsupported }
        guard packets.entries.allSatisfy({ Int64($0.offset) + Int64($0.size) <= bytes }) else { throw AudioFailure.damaged }
        let frames = packets.frames - format.leadingFrames - source.trailingFrames
        guard frames > 0 else { throw AudioFailure.damaged }
        return (Double(frames) / format.sampleRate, mp4Fields(movie, wanted), format.description.mFormatID)
    }

    /// The tags of `movie` in `names`, under FLAC's names, with no demux
    static func mp4Fields(_ movie: Data, _ names: Set<String>) -> [String: [String]] {
        var fields: [String: [String]] = [:]
        // Items read before any damage are kept
        try? movie.withUnsafeBytes { whole in
            try forEachItem(in: whole) { type, item in
                let name: String? = switch type {
                case MP4.title: "TITLE"
                case MP4.artist: "ARTIST"
                case MP4.album: "ALBUM"
                case MP4.lyrics: "LYRICS"
                case MP4.freeform: try MP4.freeformName(of: item).map { upper($0) }
                default: nil
                }
                guard let name, names.contains(name), let text = try MP4.text(of: item) else { return }
                keep(text.utf8, as: name, in: &fields)
            }
        }
        return fields
    }

    /// The first JPEG or PNG in the cover item
    static func mp4Picture(_ file: FileHandle) -> Data? {
        guard let bytes = try? Int64(file.seekToEnd()), let movie = try? movieBox(file, bytes: bytes) else { return nil }
        var found: Data?
        try? movie.withUnsafeBytes { whole in
            try forEachItem(in: whole) { type, item in
                guard type == MP4.covr else { return }
                try MP4.forEachValue(of: item) { _, value in
                    if found == nil, value.count <= largestPicture, isImage(value) { found = Data(value) }
                }
            }
        }
        return found
    }

    /// The items of `whole`, the movie with its header
    private static func forEachItem(in whole: UnsafeRawBufferPointer, _ body: (UInt32, UnsafeRawBufferPointer) throws -> Void) throws {
        guard let movie = try MP4.child([MP4.moov], in: whole) else { return }
        try MP4.forEachItem(in: movie, body)
    }

    /// The movie with its header, found by walking the boxes at the top of the file
    static func movieBox(_ file: FileHandle, bytes: Int64) throws -> Data {
        var offset: Int64 = 0
        for _ in 0..<maxBoxes {
            let box = try header(file, at: offset, count: 16, MP4.header)
            guard let size = box.size, size <= bytes - offset - Int64(box.length) else { throw AudioFailure.damaged }
            if box.id == MP4.moov {
                // shortcut: a movie over 16 MB is damaged as playback finds it, read it in parts should covers grow so large
                guard size <= ElementWalker.maxReadLength else { throw AudioFailure.damaged }
                return try read(file, at: offset, count: box.length + Int(size))
            }
            offset += Int64(box.length) + size
        }
        throw AudioFailure.damaged
    }
}

/// iTunes' item list, where Apple's and taggers' tags lie
extension MP4 {
    /// Under a meta that is a full box in ISO files but not in QuickTime's
    static func forEachItem(in movie: UnsafeRawBufferPointer, _ body: (_ type: UInt32, _ item: UnsafeRawBufferPointer) throws -> Void) throws {
        guard let box = try child([udta, meta], in: movie) else { return }
        let full = !box.dropFirst(4).starts(with: "hdlr".utf8)
        guard let items = try child([ilst], in: UnsafeRawBufferPointer(rebasing: box.dropFirst(full ? 4 : 0))) else { return }
        try ElementWalker.forEach(in: items, header: header) { header, item, _ in try body(header.id, item) }
    }

    /// A freeform item's name, after its box's version and flags
    static func freeformName(of item: UnsafeRawBufferPointer) throws -> UnsafeRawBufferPointer? {
        try child([name], in: item).map { UnsafeRawBufferPointer(rebasing: $0.dropFirst(4)) }
    }

    /// The first of the item's values that is UTF-8 text
    static func text(of item: UnsafeRawBufferPointer) throws -> String? {
        var text: String?
        try forEachValue(of: item) { type, value in
            if text == nil, type == 1 { text = String(decoding: value, as: UTF8.self) }
        }
        return text
    }

    /// Each value's type, 1 for UTF-8 text, and its bytes
    static func forEachValue(of item: UnsafeRawBufferPointer, _ body: (_ type: UInt64, _ value: UnsafeRawBufferPointer) throws -> Void) throws {
        try ElementWalker.forEach(in: item, header: header) { header, box, _ in
            guard header.id == data else { return }
            var reader = ByteReader(box)
            let type = try reader.uint(4) & 0xFF_FFFF
            try reader.skip(4)
            try body(type, try reader.take(reader.remaining))
        }
    }
}
