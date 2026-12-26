import Foundation

/// An element of a list, nil where it won't decode.
package struct Readable<Value: Decodable>: Decodable {
    package let value: Value?

    package init(from decoder: any Decoder) {
        value = try? decoder.singleValueContainer().decode(Value.self)
    }
}

extension KeyedDecodingContainer {
    /// Overwrites `value` with the key's when present, readable and `valid`.
    @discardableResult
    func read<T: Decodable>(_ value: inout T, _ key: Key, valid: (T) -> Bool = { _ in true }) -> Bool {
        if let decoded = try? decodeIfPresent(T.self, forKey: key), valid(decoded) {
            value = decoded
            return true
        }
        return false
    }

    /// One by one so a bad element loses only itself, nil without the key
    func readEach<T: Decodable>(_ key: Key) -> [T]? {
        (try? decodeIfPresent([Readable<T>].self, forKey: key))?.compactMap(\.value)
    }
}
