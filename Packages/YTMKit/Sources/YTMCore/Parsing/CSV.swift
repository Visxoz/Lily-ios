import Foundation

/// Comma- or semicolon-separated records, read tolerantly
enum CSV {
    /// Wider is no table, and costs a string per comma
    static let maxFields = 1_000

    /// As bytes since `\r\n` is one character, false past `maxFields`
    @discardableResult
    static func forEachRecord(in data: Data, _ body: ([String]) -> Bool) -> Bool {
        if let text = utf16(data) { return forEachRecord(in: Data(text.utf8), body) }
        let quote = UInt8(ascii: "\""), comma = UInt8(ascii: ","), semicolon = UInt8(ascii: ";"), cr = UInt8(ascii: "\r"), lf = UInt8(ascii: "\n")
        return data.withUnsafeBytes { bytes -> Bool in
            var record: [String] = [], field: [UInt8] = []
            field.reserveCapacity(64)
            var expectedColumns = 0
            var quoted = false
            func endField() {
                record.append(String(decoding: field, as: UTF8.self))
                field.removeAll(keepingCapacity: true)
            }
            /// Whether to read on
            func endRecord() -> Bool {
                endField()
                if expectedColumns == 0, record.count > 1 { expectedColumns = min(record.count, 16) }
                // A new array, as emptying keeps the widest record's room
                defer {
                    record = []
                    if expectedColumns > 0 { record.reserveCapacity(expectedColumns) }
                }
                guard record != [""] else { return true }
                return body(record)
            }
            var index = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
            // Decimal-comma locales save `;`-separated files, told apart by the header alone
            var commas = 0, semicolons = 0, inHeaderQuote = false
            header: for byte in bytes[index...] {
                switch byte {
                case quote: inHeaderQuote.toggle()
                case cr, lf: break header
                case comma where !inHeaderQuote: commas += 1
                case semicolon where !inHeaderQuote: semicolons += 1
                default: continue
                }
            }
            let separator = semicolons > commas ? semicolon : comma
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
                } else if byte == separator {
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

    /// Spreadsheets save UTF-16, nil without its byte order mark
    static func utf16(_ data: Data) -> String? {
        guard data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) else { return nil }
        return String(data: data, encoding: .utf16) ?? ""
    }

    /// A line `forEachRecord` reads back as `fields`, every field quoted so commas, quotes and line breaks survive
    static func record(_ fields: [String]) -> String {
        fields.map { "\"" + $0.replacing("\"", with: "\"\"") + "\"" }.joined(separator: ",") + "\r\n"
    }
}
