import Foundation

extension StringProtocol {
    /// Lower case, without accents and with full-width forms made plain, so "ＲＯＳÉ" is "rose"
    public var folded: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}

/// A search typed over rows already loaded: every word must turn up in a row, whatever its case, accents, width,
/// Chinese form or script
public struct RowQuery: Sendable {
    private let words: [String]
    /// The words as read in Latin, so Земфира finds "Zemfira"
    private let latin: [String]?

    /// Nil for a blank search
    public init?(_ text: String) {
        let plain = LyricsMatch.folded(text)
        words = plain.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return nil }
        latin = Self.latin(text, plain: plain)?.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    public func matches(_ key: String) -> Bool {
        words.allSatisfy { key.contains($0) } || latin?.allSatisfy { Self.startsWord($0, in: key) } == true
    }

    /// What a query is matched against; slow on other scripts, so worked out once a row and kept
    public static func key(_ text: String) -> String {
        let plain = LyricsMatch.folded(text)
        guard let latin = Self.latin(text, plain: plain) else { return plain }
        return plain + "\n" + latin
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

    /// Read in Latin before folding, as folding first would strip kana's voicing marks; nil when that changes nothing
    private static func latin(_ text: String, plain: String) -> String? {
        guard text.unicodeScalars.contains(where: { !$0.isASCII }),
              let latin = text.applyingTransform(.toLatin, reverse: false)?.folded, latin != plain
        else { return nil }
        return latin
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
        if sections != indexed {
            var kept: [String: String] = [:]
            rowKeys = sections.map { section in
                section.rowTexts.map { text in
                    let key = keys[text] ?? RowQuery.key(text)
                    kept[text] = key
                    return key
                }
            }
            keys = kept
            indexed = sections
        }
        var rows: [[Int]] = []
        for section in rowKeys {
            guard !Task.isCancelled else { return nil }
            rows.append(section.indices.filter { query.matches(section[$0]) })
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
        guard found != shown else { return rows[section] }
        return rows[section].filter { found.sameRow($0, in: shown) }
    }

    /// Nothing matched in the rows as they are now
    public func foundNone(in now: [Section]) -> Bool {
        sections == now && rows.allSatisfy(\.isEmpty)
    }
}

private extension Section {
    /// A song's title, artists and album, or a card's title and subtitle
    var rowTexts: [String] {
        switch self {
        case .tracks(let s): s.tracks.map { "\($0.title)\n\($0.artistNames)\n\($0.album?.name ?? "")" }
        case .cards(let s): s.cards.map { "\($0.title)\n\($0.subtitle)" }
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
