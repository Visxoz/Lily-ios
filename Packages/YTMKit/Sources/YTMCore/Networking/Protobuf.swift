import Foundation

/// Malformed or hostile bytes give nil rather than trapping
enum Protobuf {
    enum Value {
        case varint(UInt64)
        case bytes(ArraySlice<UInt8>)
    }

    typealias Fields = [(number: UInt64, value: Value)]

    static func fields(of message: ArraySlice<UInt8>, rejectingFixed known: (UInt64) -> Bool = { _ in false }) -> Fields? {
        guard let entries = entries(of: message, rejectingFixed: known) else { return nil }
        return entries.compactMap { entry in
            switch entry.wireType {
            case 0:
                var index = entry.range.lowerBound
                return varint(message, &index).map { (entry.number, .varint($0)) }
            case 2:
                return (entry.number, .bytes(message[entry.range]))
            default:
                return nil
            }
        }
    }

    /// Field `number`'s first varint
    static func varint(_ number: UInt64, in fields: Fields) -> UInt64? {
        for field in fields where field.number == number {
            if case .varint(let value) = field.value { return value }
        }
        return nil
    }

    /// Field `number`'s first length-delimited value
    static func bytes(_ number: UInt64, in fields: Fields) -> ArraySlice<UInt8>? {
        for field in fields where field.number == number {
            if case .bytes(let value) = field.value { return value }
        }
        return nil
    }

    /// Where field `number`'s first value lies, in `message`'s indices.
    static func range(of number: UInt64, in message: ArraySlice<UInt8>) -> Range<Int>? {
        entries(of: message)?.first { $0.number == number }?.range
    }

    private static func entries(
        of message: ArraySlice<UInt8>, rejectingFixed known: (UInt64) -> Bool = { _ in false }
    ) -> [(number: UInt64, wireType: UInt64, range: Range<Int>)]? {
        var entries: [(number: UInt64, wireType: UInt64, range: Range<Int>)] = []
        var index = message.startIndex
        while index < message.endIndex {
            guard let key = varint(message, &index), key >= 8, key <= UInt32.max else { return nil }
            var start = index
            switch key & 7 {
            case 0:
                guard varint(message, &index) != nil else { return nil }
            case 1, 5:
                guard !known(key >> 3) else { return nil }
                let width = key & 7 == 1 ? 8 : 4
                guard message.endIndex - index >= width else { return nil }
                index += width
            case 2:
                guard let length = varint(message, &index), length <= UInt64(message.endIndex - index) else { return nil }
                start = index
                index += Int(length)
            default:
                return nil
            }
            entries.append((key >> 3, key & 7, start..<index))
        }
        return entries
    }

    /// At most ten bytes, as a 64-bit value takes.
    static func varint(_ bytes: ArraySlice<UInt8>, _ index: inout Int) -> UInt64? {
        var value: UInt64 = 0
        for shift in stride(from: UInt64(0), to: 70, by: 7) {
            guard index < bytes.endIndex else { return nil }
            let byte = bytes[index]
            index += 1
            guard shift != 63 || byte < 2 else { return nil }
            value |= UInt64(byte & 0x7f) << shift
            if byte < 0x80 { return value }
        }
        return nil
    }

    /// A length-delimited field.
    static func field(_ number: UInt64, _ value: some DataProtocol) -> Data {
        var data = encoded(number << 3 | 2)
        data += encoded(UInt64(value.count))
        data += value
        return data
    }

    /// A varint field, negative numbers as their two's complement as protobuf's int64 sends them.
    static func field(_ number: UInt64, _ value: Int64) -> Data {
        encoded(number << 3) + encoded(UInt64(bitPattern: value))
    }

    private static func encoded(_ value: UInt64) -> Data {
        var data = Data()
        var value = value
        while value >= 0x80 {
            data.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
        return data
    }
}
