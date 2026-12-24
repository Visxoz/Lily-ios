import Foundation

/// A read-only view into a parsed InnerTube response. Every step is optional, so an item in an odd shape reads as
/// missing rather than failing the page. Lookups stay on `NSDictionary`/`NSArray`, as a Swift cast copies each step.
struct JSON: @unchecked Sendable {
    // `@unchecked`: the wrapped Foundation containers are immutable once parsed and never handed out mutably.
    let raw: Any?

    init(_ raw: Any?) {
        self.raw = raw
    }

    init(data: Data) throws {
        do {
            raw = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw YTMError(.parse, String(localized: "YouTube sent a reply that isn't JSON"))
        }
    }

    static let missing = JSON(nil)

    subscript(key: String) -> JSON {
        JSON((raw as? NSDictionary)?.object(forKey: key))
    }

    subscript(_ k1: String, _ k2: String) -> JSON {
        guard let d1 = raw as? NSDictionary, let v1 = d1.object(forKey: k1) as? NSDictionary else { return .missing }
        return JSON(v1.object(forKey: k2))
    }

    subscript(_ k1: String, _ k2: String, _ k3: String) -> JSON {
        guard let d1 = raw as? NSDictionary,
              let d2 = d1.object(forKey: k1) as? NSDictionary,
              let d3 = d2.object(forKey: k2) as? NSDictionary
        else { return .missing }
        return JSON(d3.object(forKey: k3))
    }

    subscript(_ k1: String, _ k2: String, _ k3: String, _ k4: String) -> JSON {
        guard let d1 = raw as? NSDictionary,
              let d2 = d1.object(forKey: k1) as? NSDictionary,
              let d3 = d2.object(forKey: k2) as? NSDictionary,
              let d4 = d3.object(forKey: k3) as? NSDictionary
        else { return .missing }
        return JSON(d4.object(forKey: k4))
    }

    subscript(index: Int) -> JSON {
        guard let list = raw as? NSArray, index >= 0, index < list.count else { return .missing }
        return JSON(list.object(at: index))
    }

    subscript(path: String...) -> JSON {
        var current = raw
        for key in path {
            guard let dict = current as? NSDictionary, let next = dict.object(forKey: key) else { return .missing }
            current = next
        }
        return JSON(current)
    }

    var exists: Bool { raw != nil && !(raw is NSNull) }
    var isObject: Bool { raw is NSDictionary }
    var isArray: Bool { raw is NSArray }
    var string: String? { raw as? String }
    var bool: Bool? { (raw as? NSNumber)?.boolValue ?? (raw as? String).flatMap(Bool.init) }

    var int: Int? {
        if let n = raw as? NSNumber { return n.intValue }
        return (raw as? String).flatMap { Int($0) }
    }

    /// Finite only, as a string such as "nan" or "inf" parses too and would slip past any bound
    var double: Double? {
        let value = (raw as? NSNumber)?.doubleValue ?? (raw as? String).flatMap { Double($0) }
        return value?.isFinite == true ? value : nil
    }

    /// Zero-copy view over an underlying `NSArray`
    struct Elements: RandomAccessCollection {
        private let list: NSArray?

        init(_ list: NSArray?) {
            self.list = list
        }

        var startIndex: Int { 0 }
        var endIndex: Int { list?.count ?? 0 }

        subscript(position: Int) -> JSON {
            guard let list else { return .missing }
            return JSON(list.object(at: position))
        }
    }

    var elements: Elements { Elements(raw as? NSArray) }

    var array: [JSON] {
        guard let list = raw as? NSArray, list.count > 0 else { return [] }
        let count = list.count
        var out: [JSON] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            out.append(JSON(list.object(at: i)))
        }
        return out
    }

    /// An array's last element, without wrapping the rest.
    var last: JSON { JSON((raw as? NSArray)?.lastObject) }

    /// The value of a one-key object, whatever the key: InnerTube wraps items as `{"someRenderer": {...}}`.
    var onlyValue: (key: String, value: JSON)? {
        guard let dict = raw as? NSDictionary, dict.count == 1 else { return nil }
        for (k, v) in dict {
            guard let key = k as? String else { return nil }
            return (key, JSON(v))
        }
        return nil
    }

    /// The first of two keys that is present.
    func first(_ first: String, _ second: String) -> JSON {
        guard let dict = raw as? NSDictionary else { return .missing }
        if let v1 = dict.object(forKey: first), !(v1 is NSNull) { return JSON(v1) }
        if let v2 = dict.object(forKey: second), !(v2 is NSNull) { return JSON(v2) }
        return .missing
    }

    /// Whether `key` is set anywhere within, at any depth.
    func contains(key: String) -> Bool {
        if let dict = raw as? NSDictionary {
            return dict.object(forKey: key) != nil || dict.contains { JSON($0.value).contains(key: key) }
        }
        return elements.contains { $0.contains(key: key) }
    }
}

// MARK: - Text

extension JSON {
    /// A text object's words: `{"runs": [{"text": …}]}` or `{"simpleText": …}`.
    var text: String? {
        guard let dict = raw as? NSDictionary else { return raw as? String }
        if let simple = dict.object(forKey: "simpleText") as? String { return simple }
        guard let runs = dict.object(forKey: "runs") as? NSArray, runs.count > 0 else { return nil }
        if runs.count == 1 {
            return (runs.object(at: 0) as? NSDictionary)?.object(forKey: "text") as? String ?? ""
        }
        var out = ""
        for i in 0..<runs.count {
            if let t = (runs.object(at: i) as? NSDictionary)?.object(forKey: "text") as? String { out += t }
        }
        return out
    }

    var runs: [JSON] { self["runs"].array }
}

extension Data {
    /// Base64url, padded or not, which `init(base64Encoded:)` can't read.
    init?(base64URLEncoded text: some StringProtocol) {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4))
    }

    /// Base64url without padding, as JWTs and PKCE spell it
    func base64URLEncodedString() -> String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension ContiguousBytes {
    /// Lowercase two digits a byte, kept artwork's file names depend on it
    public var hex: String {
        withUnsafeBytes { bytes in
            String(unsafeUninitializedCapacity: bytes.count * 2) { out in
                for (index, byte) in bytes.enumerated() {
                    let high = byte >> 4, low = byte & 15
                    out[2 * index] = high + (high < 10 ? 48 : 87)
                    out[2 * index + 1] = low + (low < 10 ? 48 : 87)
                }
                return bytes.count * 2
            }
        }
    }
}
