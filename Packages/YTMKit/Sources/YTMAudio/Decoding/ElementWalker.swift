/// Walks EBML elements, MP4 boxes or FLAC's metadata blocks as the bytes arrive in pieces of any size, where only the element being read,
/// which is always small, is ever copied, and only when it is split across two pieces.
struct ElementWalker {
    struct Header {
        let id: UInt32
        /// Bytes of the header itself.
        let length: Int
        /// Bytes of the body, or nil when unknown or running to the file's end.
        let size: Int64?
    }

    enum Action {
        /// Its children follow as elements of their own.
        case enter
        case read
        case skip
    }

    /// Reads a header from the front of `bytes`, or returns nil when more bytes are needed. With `maxHeaderLength`
    /// bytes it never returns nil.
    typealias HeaderReader = (UnsafeRawBufferPointer) throws -> Header?

    /// Larger reads than this are a broken file rather than a header.
    static let maxReadLength: Int64 = 16 << 20

    /// A header, or the body being read, split across two pieces.
    private var carry: [UInt8] = []
    private var reading: (header: Header, size: Int, offset: Int64)?
    private var skipping: Int64 = 0
    /// The file offset of the next byte to arrive.
    private var position: Int64 = 0

    /// `position` is where the first byte walked lies in the file, at an element's start.
    init(startingAt position: Int64 = 0) {
        self.position = position
    }

    /// On disk we can jump over the rest of an ignored body without reading it
    mutating func skip(upTo limit: Int64) -> Int64 {
        let count = min(skipping, max(limit, 0), Int64.max - position)
        skipping -= count
        position += count
        return count
    }

    /// `action` gets each element's header and its body's offset in the file; `element` gets each element
    /// read whole, with its body and the body's offset.
    mutating func walk(
        _ bytes: UnsafeRawBufferPointer, maxHeaderLength: Int, header readHeader: HeaderReader,
        action: (Header, Int64) throws -> Action,
        element: (Header, UnsafeRawBufferPointer, Int64) throws -> Void
    ) throws {
        guard position <= Int64.max - Int64(bytes.count) else { throw AudioFailure.damaged }
        defer { position += Int64(bytes.count) }
        // Only the beginning of a piece can continue a previous body.
        var index = 0
        if skipping > 0 {
            index = Int(min(skipping, Int64(bytes.count)))
            skipping -= Int64(index)
        } else if let (header, size, offset) = reading {
            index = min(size - carry.count, bytes.count)
            if carry.isEmpty, index == size {
                try element(header, UnsafeRawBufferPointer(rebasing: bytes[..<size]), offset)
            } else {
                carry.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[..<index]))
                guard carry.count == size else { return }
                try carry.withUnsafeBytes { try element(header, $0, offset) }
                // A movie with its cover can run to megabytes. Release it after parsing.
                carry.removeAll(keepingCapacity: size <= 64 << 10)
            }
            reading = nil
        }

        while index < bytes.count {
            let header: Header
            if index != 0 || carry.isEmpty {
                let rest = UnsafeRawBufferPointer(rebasing: bytes[index...])
                guard let parsed = try readHeader(rest) else {
                    guard rest.count < maxHeaderLength else { throw AudioFailure.damaged }
                    carry.append(contentsOf: rest)
                    return
                }
                header = parsed
                index += parsed.length
            } else {
                let before = carry.count
                carry.append(contentsOf: bytes.prefix(maxHeaderLength - before))
                guard let parsed = try carry.withUnsafeBytes(readHeader) else {
                    guard carry.count < maxHeaderLength else { throw AudioFailure.damaged }
                    return
                }
                carry.removeAll(keepingCapacity: true)
                header = parsed
                index = parsed.length - before
            }
            let offset = position + Int64(index)
            switch try action(header, offset) {
            case .enter:
                break
            case .skip:
                let size = header.size ?? .max
                let rest = bytes.count - index
                if size > rest {
                    skipping = size - Int64(rest)
                    return
                }
                index += Int(size)
            case .read:
                guard let size = header.size, (0...Self.maxReadLength).contains(size) else { throw AudioFailure.damaged }
                // Almost every block is whole. Keep the pending read only across a piece boundary.
                if size <= bytes.count - index {
                    let end = index + Int(size)
                    try element(header, UnsafeRawBufferPointer(rebasing: bytes[index..<end]), offset)
                    index = end
                } else {
                    reading = (header, Int(size), offset)
                    carry.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[index...]))
                    return
                }
            }
        }
    }

    /// `bytes` must hold whole elements; offsets are within `bytes`. One of unknown size runs to the end.
    static func forEach(
        in bytes: UnsafeRawBufferPointer,
        header readHeader: HeaderReader,
        _ body: (Header, UnsafeRawBufferPointer, Int) throws -> Void
    ) throws {
        var index = 0
        while index < bytes.count {
            guard let header = try readHeader(UnsafeRawBufferPointer(rebasing: bytes[index...])) else {
                throw AudioFailure.damaged
            }
            let start = index + header.length
            let length = header.size.map { Int(clamping: $0) } ?? bytes.count - start
            // Compared with what is left rather than added, as a damaged size could overflow.
            guard length <= bytes.count - start else { throw AudioFailure.damaged }
            try body(header, UnsafeRawBufferPointer(rebasing: bytes[start..<start + length]), start)
            index = start + length
        }
    }
}

/// Big-endian; throws rather than reading past the end.
struct ByteReader {
    private let bytes: UnsafeRawBufferPointer
    private(set) var offset = 0

    init(_ bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
    }

    var remaining: Int { bytes.count - offset }

    @inline(__always)
    mutating func skip(_ count: Int) throws {
        guard count >= 0, count <= remaining else { throw AudioFailure.damaged }
        offset += count
    }

    @inline(__always)
    mutating func uint(_ count: Int) throws -> UInt64 {
        guard (0...8).contains(count), count <= remaining else { throw AudioFailure.damaged }
        defer { offset += count }
        // Container fields can start at any byte, including in an unaligned slice of the input.
        switch count {
        case 0: return 0
        case 1: return UInt64(bytes[offset])
        case 2: return UInt64(UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
        case 4: return UInt64(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        case 8: return UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
        default: return (offset..<offset + count).reduce(0) { $0 << 8 | UInt64(bytes[$1]) }
        }
    }

    @inline(__always)
    mutating func take(_ count: Int) throws -> UnsafeRawBufferPointer {
        guard count >= 0, count <= remaining else { throw AudioFailure.damaged }
        defer { offset += count }
        return UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + count])
    }
}
