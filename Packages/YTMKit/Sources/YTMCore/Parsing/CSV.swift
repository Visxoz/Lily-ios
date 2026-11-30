import Foundation

/// Comma-separated records, read tolerantly
enum CSV {
    /// Wider is no table, and costs a string per comma
    static let maxFields = 1_000

    /// Until `body` answers false, read as bytes since `\r\n` is one character, false past `maxFields`
    @discardableResult
    static func forEachRecord(in data: Data, _ body: ([String]) -> Bool) -> Bool {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            // Spreadsheets save UTF-16
            return forEachRecord(in: Data((String(data: data, encoding: .utf16) ?? "").utf8), body)
        }
        let quote = UInt8(ascii: "\""), comma = UInt8(ascii: ","), cr = UInt8(ascii: "\r"), lf = UInt8(ascii: "\n")
        return data.withUnsafeBytes { bytes -> Bool in
            var record: [String] = [], field: [UInt8] = []
            var quoted = false
            func endField() {
                record.append(String(decoding: field, as: UTF8.self))
                field.removeAll(keepingCapacity: true)
            }
            /// Whether to read on
            func endRecord() -> Bool {
                endField()
                // A new array, as emptying keeps the widest record's room
                defer { record = [] }
                guard record != [""] else { return true }
                return body(record)
            }
            var index = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
            while index < bytes.count {
                let byte = bytes[index]
                if quoted {
                    if byte != quote {
                        field.append(byte)
                    } else if index + 1 < bytes.count, bytes[index + 1] == quote {
                        field.append(quote)
                        index += 1
                    } else {
                        quoted = false
                    }
                } else if byte == quote, field.isEmpty {
                    quoted = true
                } else if byte == comma {
                    guard record.count < maxFields - 1 else { return false }
                    endField()
                } else if byte == cr || byte == lf {
                    if byte == cr, index + 1 < bytes.count, bytes[index + 1] == lf { index += 1 }
                    guard endRecord() else { return true }
                } else {
                    // A quote mid-field is kept
                    field.append(byte)
                }
                index += 1
            }
            _ = endRecord()
            return true
        }
    }
}
