import Foundation

extension StringProtocol {
    /// Lower case, without accents and with full-width forms made plain, so "ＲＯＳÉ" is "rose"
    public var folded: String {
        let utf8 = self.utf8
        var hasUpper = false
        var isASCII = true
        for byte in utf8 {
            if byte >= 0x80 {
                isASCII = false
                break
            }
            if byte >= 65, byte <= 90 { hasUpper = true }
        }
        if isASCII {
            if !hasUpper { return String(self) }
            return String(unsafeUninitializedCapacity: utf8.count) { buf in
                var i = 0
                for byte in utf8 {
                    buf[i] = byte >= 65 && byte <= 90 ? byte | 0x20 : byte
                    i += 1
                }
                return i
            }
        }
        return folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}

/// A search typed over rows already loaded, every word must turn up in a row, whatever its case, accents, width,
/// Chinese form or script
public struct RowQuery: Sendable, Equatable {
    private enum Boundary { case none, character, wordStart }

    private let words: [[UInt8]]
    private let boundary: Boundary
    /// The words as read in Latin, so Земфира finds "Zemfira"
    private let latin: [[UInt8]]?

    /// Nil for a blank search
    public init?(_ text: String) {
        let plain = LyricsMatch.folded(text)
        let words = Self.words(plain)
        guard !words.isEmpty else { return nil }
        self.words = words
        boundary = words.allSatisfy { $0.allSatisfy { $0 < 0x80 } } ? .none : .character
        latin = Self.latin(text, plain: plain).map(Self.words)
    }

    private static func words(_ text: String) -> [[UInt8]] {
        canonical(text).split(whereSeparator: \.isWhitespace).map { Array($0.utf8) }
    }

    /// Only plain byte searches narrow predictably, another letter can change a whole word's Latin reading
    fileprivate func narrows(_ previous: Self) -> Bool {
        guard boundary == .none, previous.boundary == .none, latin == nil, previous.latin == nil,
              words.count >= previous.words.count else { return false }
        return previous.words.indices.allSatisfy { words[$0].starts(with: previous.words[$0]) }
    }

    /// Compares a key prepared by `RowQuery.key(_:)`
    public func matches(_ key: String) -> Bool {
        var contiguous = key
        return contiguous.withUTF8 { bytes in
            words.allSatisfy { Self.contains($0, in: key, bytes: bytes, boundary: boundary) }
                || latin?.allSatisfy { Self.contains($0, in: key, bytes: bytes, boundary: .wordStart) } == true
        }
    }

    /// What a query is matched against, slow on other scripts, so worked out once a row and kept
    public static func key(_ text: String) -> String {
        let plain = LyricsMatch.folded(text)
        guard let latin = Self.latin(text, plain: plain) else { return canonical(plain) }
        return canonical(plain + "\n" + latin)
    }

    /// Compose once so canonically equivalent characters have the same bytes in rows and queries
    private static func canonical(_ text: String) -> String {
        guard !text.utf8.allSatisfy({ $0 < 0x80 }) else { return text }
        // Foundation hands back a bridged string, so make it native once rather than on every match
        var composed = text.precomposedStringWithCanonicalMapping
        composed.makeContiguousUTF8()
        return composed
    }

    private static func contains(
        _ word: [UInt8], in key: String, bytes: UnsafeBufferPointer<UInt8>, boundary: Boundary
    ) -> Bool {
        guard let base = bytes.baseAddress, let first = word.first else { return false }
        // Only look for starts with room for the whole word
        let limit = bytes.count - word.count + 1
        var offset = 0
        while offset < limit, let hit = memchr(base + offset, Int32(first), limit - offset) {
            let i = UnsafeRawPointer(base).distance(to: hit)
            offset = i + 1
            guard bytes[i..<(i + word.count)].elementsEqual(word) else { continue }
            if boundary == .none { return true }
            // A byte match may cover only part of a character
            let start = key.utf8.index(key.startIndex, offsetBy: i)
            let end = key.utf8.index(start, offsetBy: word.count)
            guard let lower = start.samePosition(in: key), end.samePosition(in: key) != nil else { continue }
            // One kana can read as just "a", so Latin readings only count at the start of a word
            if boundary != .wordStart || lower == key.startIndex { return true }
            let before = key[key.index(before: lower)]
            if !before.isLetter && !before.isNumber { return true }
        }
        return false
    }

    /// Read in Latin before folding, as folding first would strip kana's voicing marks, nil when that changes nothing
    private static func latin(_ text: String, plain: String) -> String? {
        guard needsLatinTransform(text),
              let latin = text.applyingTransform(.toLatin, reverse: false)?.folded, latin != plain
        else { return nil }
        return latin
    }

    /// Skips ICU transliteration when every scalar is already Latin or common punctuation
    private static func needsLatinTransform(_ text: String) -> Bool {
        guard text.utf8.contains(where: { $0 >= 0x80 }) else { return false }
        return text.unicodeScalars.contains { scalar in
            let v = scalar.value
            if v <= 0x024F { return false }
            if v >= 0x1E00, v <= 0x1EFF { return false }
            if v >= 0x2000, v <= 0x206F { return false }
            return true
        }
    }
}

/// Finds a page's rows matching a search off the main actor, each row's key kept while its text stays the same
public actor RowSearch {
    private var indexed: [Section] = []
    private var rowKeys: [[String]] = []
    private var last: (query: RowQuery, rows: [[Int]])?

    public init() {}

    /// Nil once a newer search has taken over
    public func matches(_ query: RowQuery, in sections: [Section]) -> RowMatches? {
        guard !Task.isCancelled else { return nil }
        if !Section.sameSections(sections, indexed) {
            guard let nextKeys = keys(for: sections) else { return nil }
            rowKeys = nextKeys
            indexed = sections
            last = nil
        }
        if let last, last.query == query { return RowMatches(sections: sections, rows: last.rows) }
        let candidates = last.flatMap { query.narrows($0.query) ? $0.rows : nil }
        var rows: [[Int]] = []
        rows.reserveCapacity(rowKeys.count)
        for (offset, section) in rowKeys.enumerated() {
            var matched: [Int] = []
            let previous = candidates?[offset]
            for i in 0..<(previous?.count ?? section.count) {
                if i & 255 == 0, Task.isCancelled { return nil }
                let index = previous?[i] ?? i
                if query.matches(section[index]) { matched.append(index) }
            }
            rows.append(matched)
        }
        last = (query, rows)
        return RowMatches(sections: sections, rows: rows)
    }

    /// Appending a batch only needs new keys, build a temporary lookup if an edit moved existing rows
    private func keys(for sections: [Section]) -> [[String]]? {
        var result: [[String]] = []
        for (offset, section) in sections.enumerated() {
            let old = indexed.indices.contains(offset) && section.sameKind(as: indexed[offset]) ? indexed[offset] : nil
            let oldKeys = old == nil ? [] : rowKeys[offset]
            var keys: [String] = []
            keys.reserveCapacity(section.rowCount)
            var moved: [String: String]?
            for i in 0..<section.rowCount {
                if i & 31 == 0, Task.isCancelled { return nil }
                if let old, oldKeys.indices.contains(i) {
                    if section.sameText(i, in: old) {
                        keys.append(oldKeys[i])
                        continue
                    }
                    if moved == nil {
                        var lookup = [String: String](minimumCapacity: oldKeys.count - i)
                        for j in i..<oldKeys.count {
                            if j & 31 == 0, Task.isCancelled { return nil }
                            lookup[old.rowText(j)] = oldKeys[j]
                        }
                        moved = lookup
                    }
                }
                let text = section.rowText(i)
                keys.append(moved?[text] ?? RowQuery.key(text))
            }
            result.append(keys)
        }
        return result
    }
}

/// Each section's matching rows by index, as found in `sections`
public struct RowMatches: Sendable {
    let sections: [Section]
    let rows: [[Int]]

    /// After an edit or a further batch, only rows still the same as when found, until searched again
    public func rows(_ section: Int, in now: [Section]) -> [Int] {
        guard rows.indices.contains(section), now.indices.contains(section) else { return [] }
        let found = sections[section], shown = now[section]
        guard !Section.sameSection(found, shown) else { return rows[section] }
        return rows[section].filter { found.sameRow($0, in: shown) }
    }

    /// Nothing matched in the rows as they are now
    public func foundNone(in now: [Section]) -> Bool {
        Section.sameSections(sections, now) && rows.allSatisfy(\.isEmpty)
    }
}

private extension Section {
    /// O(1) CoW storage-identity check before falling back to structural equality
    static func sameSections(_ a: [Section], _ b: [Section]) -> Bool {
        guard a.count == b.count else { return false }
        let sameStorage = a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in pa.baseAddress == pb.baseAddress }
        }
        if sameStorage { return true }
        for i in a.indices where !sameSection(a[i], b[i]) {
            return false
        }
        return true
    }

    static func sameSection(_ a: Section, _ b: Section) -> Bool {
        switch (a, b) {
        case (.tracks(let x), .tracks(let y)):
            guard x.title == y.title, x.mode == y.mode, x.numbered == y.numbered, x.more == y.more,
                  x.tracks.count == y.tracks.count
            else { return false }
            let sameBuffer = x.tracks.withUnsafeBufferPointer { px in
                y.tracks.withUnsafeBufferPointer { py in px.baseAddress == py.baseAddress }
            }
            return sameBuffer || x.tracks == y.tracks
        case (.cards(let x), .cards(let y)):
            guard x.title == y.title, x.layout == y.layout, x.more == y.more,
                  x.cards.count == y.cards.count
            else { return false }
            let sameBuffer = x.cards.withUnsafeBufferPointer { px in
                y.cards.withUnsafeBufferPointer { py in px.baseAddress == py.baseAddress }
            }
            return sameBuffer || x.cards == y.cards
        default:
            return false
        }
    }

    var rowCount: Int {
        switch self {
        case .tracks(let s): s.tracks.count
        case .cards(let s): s.cards.count
        }
    }

    func sameKind(as other: Section) -> Bool {
        switch (self, other) {
        case (.tracks, .tracks), (.cards, .cards): true
        default: false
        }
    }

    /// A like or a new thumbnail leaves the search key alone
    func sameText(_ index: Int, in other: Section) -> Bool {
        switch (self, other) {
        case (.tracks(let a), .tracks(let b)):
            let x = a.tracks[index], y = b.tracks[index]
            return x.title == y.title && x.album?.name == y.album?.name && x.artists == y.artists
        case (.cards(let a), .cards(let b)):
            let x = a.cards[index], y = b.cards[index]
            return x.title == y.title && x.subtitle == y.subtitle
        default: return false
        }
    }

    /// A song's title, artists and album, or a card's title and subtitle
    func rowText(_ index: Int) -> String {
        switch self {
        case .tracks(let s):
            let track = s.tracks[index]
            return "\(track.title)\n\(track.artistNames)\n\(track.album?.name ?? "")"
        case .cards(let s):
            let card = s.cards[index]
            return "\(card.title)\n\(card.subtitle)"
        }
    }

    func sameRow(_ index: Int, in other: Section) -> Bool {
        switch (self, other) {
        case (.tracks(let a), .tracks(let b)): b.tracks.indices.contains(index) && a.tracks[index] == b.tracks[index]
        case (.cards(let a), .cards(let b)): b.cards.indices.contains(index) && a.cards[index] == b.cards[index]
        default: false
        }
    }
}
