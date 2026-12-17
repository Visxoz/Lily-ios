import Foundation

/// googlevideo's framing of a SABR answer: parts, each a type and a size in UMP's own varint, which a chunk of the
/// answer may end part way through
struct UMPReader {
    /// No part of a song comes near this, so a larger one means a broken answer rather than one to buffer
    static let maxPart = 2 << 20

    private var buffer = Data()
    private var start = 0

    /// Whether every byte so far belongs to a whole part
    var isAtPartBoundary: Bool { start == buffer.endIndex }

    mutating func append(_ data: Data) {
        // Whole parts can use the network chunk directly, only split ones need joining
        if isAtPartBoundary {
            buffer = data
            start = data.startIndex
            return
        }
        var used = start - buffer.startIndex
        if used > 0, used >= buffer.count / 2 {
            buffer.removeSubrange(..<start)
            used = 0
        }
        buffer.append(data)
        start = buffer.startIndex + used
    }

    /// The next whole part, or nil until more arrives
    mutating func next() throws(SABRFailure) -> (type: Int, payload: Data)? {
        var index = start
        guard let type = Self.varint(buffer, &index), let size = Self.varint(buffer, &index) else { return nil }
        guard size <= Self.maxPart else { throw .malformed }
        guard buffer.endIndex - index >= size else { return nil }
        start = index + size
        return (type, buffer[index..<start])
    }

    /// Its length is told by the first byte's leading ones, the value little-endian: not protobuf's varint
    static func varint<Bytes: RandomAccessCollection<UInt8>>(_ bytes: Bytes, _ index: inout Bytes.Index) -> Int? {
        guard index < bytes.endIndex else { return nil }
        let first = Int(bytes[index])
        let length = first < 0x80 ? 1 : first < 0xC0 ? 2 : first < 0xE0 ? 3 : first < 0xF0 ? 4 : 5
        guard bytes.distance(from: index, to: bytes.endIndex) >= length else { return nil }
        let at = index
        let byte = { (offset: Int) in Int(bytes[bytes.index(at, offsetBy: offset)]) }
        let value = switch length {
        case 1: first
        case 2: first & 0x3F | byte(1) << 6
        case 3: first & 0x1F | byte(1) << 5 | byte(2) << 13
        case 4: first & 0x0F | byte(1) << 4 | byte(2) << 12 | byte(3) << 20
        default: byte(1) | byte(2) << 8 | byte(3) << 16 | byte(4) << 24
        }
        index = bytes.index(index, offsetBy: length)
        return value
    }
}

enum SABRFailure: Error, Equatable {
    /// An answer that breaks UMP's framing or a segment that isn't the length its header gave
    case malformed
    /// googlevideo answered with this status
    case status(Int)
    /// It reported an error of its own
    case server
    /// Requests stopped bringing media, as when it holds back for a PO token it hasn't had
    case stalled
    /// It refused the PO tokens
    case refused
}
