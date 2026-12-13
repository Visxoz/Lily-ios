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
public struct RowQuery: Sendable {
    private let words: [String]
    /// UTF-8 bytes of `words` when every word is pure ASCII, enabling direct byte scans over pre-folded keys
    private let asciiWords: [[UInt8]]?
    /// The words as read in Latin, so Земфира finds "Zemfira"
    private let latin: [String]?

    /// Nil for a blank search
    public init?(_ text: String) {
        let plain = LyricsMatch.folded(text)
        let split = plain.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !split.isEmpty else { return nil }
        words = split
        asciiWords = split.allSatisfy { $0.utf8.allSatisfy { $0 < 0x80 } } ? split.map { Array($0.utf8) } : nil
        latin = Self.latin(text, plain: plain)?.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    public func matches(_ key: String) -> Bool {
        let direct: Bool
        if let asciiWords {
            if let matched = key.utf8.withContiguousStorageIfAvailable({ buf in
                asciiWords.allSatisfy { Self.containsBytes($0, in: buf) }
            }) {
                direct = matched
            } else {
                // Small strings have no contiguous buffer pointer, so walk `utf8` directly
                let utf8 = key.utf8
                direct = asciiWords.allSatisfy { Self.containsBytes($0, in: utf8) }
            }
        } else {
            direct = words.allSatisfy { key.contains($0) }
        }
        return direct || latin?.allSatisfy { Self.startsWord($0, in: key) } == true
    }

    /// What a query is matched against, slow on other scripts, so worked out once a row and kept
    public static func key(_ text: String) -> String {
        let plain = LyricsMatch.folded(text)
        guard let latin = Self.latin(text, plain: plain) else { return plain }
        return plain + "\n" + latin
    }

    private static func containsBytes(_ needle: [UInt8], in haystack: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = needle.count
        let h = haystack.count
        guard n > 0, n <= h else { return n == 0 }
        let first = needle[0]
        let lastStart = h - n
        var i = 0
        while i <= lastStart {
            if haystack[i] == first {
                var j = 1
                while j < n, haystack[i + j] == needle[j] { j += 1 }
                if j == n { return true }
            }
            i += 1
        }
        return false
    }

    private static func containsBytes(_ needle: [UInt8], in haystack: String.UTF8View) -> Bool {
        let n = needle.count
        let h = haystack.count
        guard n > 0, n <= h else { return n == 0 }
        let first = needle[0]
        var start = haystack.startIndex
        var remaining = h
        while remaining >= n {
            if haystack[start] == first {
                var i = haystack.index(after: start)
                var j = 1
                while j < n, haystack[i] == needle[j] {
                    haystack.formIndex(after: &i)
                    j += 1
                }
                if j == n { return true }
            }
            haystack.formIndex(after: &start)
            remaining -= 1
        }
        return false
    }

    /// A word read in Latin is short and loose, one kana being "a", so it only counts at the start of a word
    private static func startsWord(_ word: String, in key: String) -> Bool {
        var rest = key[...]
        while let found = rest.firstRange(of: word) {
            if found.lowerBound == key.startIndex { return true }
            let before = key[key.index(before: found.lowerBound)]
            if !before.isLetter && !before.isNumber { return true }
            rest = key[key.index(after: found.lowerBound)...]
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
    /// By a row's text, so a further batch or an edit only works out the rows it brings
    private var keys: [String: String] = [:]

    public init() {}

    /// Nil once a newer search has taken over
    public func matches(_ query: RowQuery, in sections: [Section]) -> RowMatches? {
        if !Section.sameSections(sections, indexed) {
            let totalRows = sections.reduce(0) { $0 + $1.rowCount }
            var kept: [String: String] = [:]
            kept.reserveCapacity(totalRows)
            var nextKeys: [[String]] = []
            nextKeys.reserveCapacity(sections.count)
            for section in sections {
                var sectionKeys: [String] = []
                sectionKeys.reserveCapacity(section.rowCount)
                section.forEachRowText { text in
                    let key = keys[text] ?? RowQuery.key(text)
                    kept[text] = key
                    sectionKeys.append(key)
                }
                nextKeys.append(sectionKeys)
            }
            keys = kept
            rowKeys = nextKeys
            indexed = sections
        }
        var rows: [[Int]] = []
        rows.reserveCapacity(rowKeys.count)
        for section in rowKeys {
            var matched: [Int] = []
            for index in section.indices {
                if index & 255 == 0, Task.isCancelled { return nil }
                if query.matches(section[index]) { matched.append(index) }
            }
            rows.append(matched)
        }
        return RowMatches(sections: sections, rows: rows)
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

    /// A song's title, artists and album, or a card's title and subtitle
    func forEachRowText(_ body: (String) -> Void) {
        switch self {
        case .tracks(let s):
            for track in s.tracks {
                body("\(track.title)\n\(track.artistNames)\n\(track.album?.name ?? "")")
            }
        case .cards(let s):
            for card in s.cards {
                body("\(card.title)\n\(card.subtitle)")
            }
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
