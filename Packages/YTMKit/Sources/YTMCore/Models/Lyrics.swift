import Foundation

public struct Lyrics: Codable, Hashable, Sendable {
    /// A word or syllable as sung, its text keeping any space after it.
    public struct Word: Codable, Hashable, Sendable {
        public var text: String
        public var start: Double
        public var end: Double
    }

    /// Far past any song's, as a site's or uploader's can run to hundreds of thousands and the panel lays out them all
    static let maxLines = 5_000

    public var lines: [String]
    /// Each line's start in seconds when synced, else empty.
    public var starts: [Double]
    /// Each line's end where every line has one, else empty.
    public var ends: [Double]
    /// Each line's words when sung word by word, else empty; a line may still have none.
    public var words: [[Word]]
    /// Each line's translation, "" where it has none; empty without any.
    public var translations: [String]
    /// Each line in Latin letters, likewise.
    public var romanised: [String]
    /// A duet's second singer's lines, shown trailing
    public var trailing: IndexSet
    /// Each line's background vocals, not in its words, likewise
    public var background: [String]
    /// Their timed words, likewise
    public var backgroundWords: [[Word]]
    /// Where they come from, such as "Source: Musixmatch".
    public var source: String
    /// Lines with censored words filled in from another site, each holding its other form so the setting can swap back
    public var refills: [Int: String] = [:]
    /// Whether `lines` show the filled-in form of `refills`
    public var filled = false

    public init(
        lines: [String], starts: [Double] = [], ends: [Double] = [], words: [[Word]] = [], translations: [String] = [],
        romanised: [String] = [], trailing: IndexSet = [], background: [String] = [], backgroundWords: [[Word]] = [],
        source: String = ""
    ) {
        self.lines = lines
        self.starts = starts
        self.ends = ends
        self.words = words
        self.translations = translations
        self.romanised = romanised
        self.trailing = trailing
        self.background = background
        self.backgroundWords = backgroundWords
        self.source = source
    }

    /// Saves before 1.0.9 lack refills
    public init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        lines = try file.decode([String].self, forKey: .lines)
        guard lines.count <= Self.maxLines else {
            throw DecodingError.dataCorruptedError(forKey: .lines, in: file, debugDescription: "Too many lines")
        }
        starts = try file.decode([Double].self, forKey: .starts)
        ends = try file.decode([Double].self, forKey: .ends)
        // Saves before 1.1.1 may hold them
        if !Self.areTimes(starts) { (starts, ends) = ([], []) }
        words = try file.decode([[Word]].self, forKey: .words)
        translations = try file.decode([String].self, forKey: .translations)
        romanised = try file.decode([String].self, forKey: .romanised)
        trailing = try file.decode(IndexSet.self, forKey: .trailing)
        background = try file.decode([String].self, forKey: .background)
        backgroundWords = try file.decode([[Word]].self, forKey: .backgroundWords)
        source = try file.decode(String.self, forKey: .source)
        refills = try file.decodeIfPresent([Int: String].self, forKey: .refills) ?? [:]
        filled = try file.decodeIfPresent(Bool.self, forKey: .filled) ?? false
    }

    public var isSynced: Bool { !starts.isEmpty && starts.count == lines.count }
    public var isWordSynced: Bool { isSynced && words.count == lines.count }
    public var hasTranslations: Bool { !translations.isEmpty && translations.count == lines.count }
    public var isRomanised: Bool { !romanised.isEmpty && romanised.count == lines.count }
    public var hasBackground: Bool { !background.isEmpty && background.count == lines.count }
    public var isBackgroundWordSynced: Bool { isSynced && backgroundWords.count == lines.count }

    /// False where over half the lines share a moment, as an untimed upload stamped 0:00 throughout does
    static func areTimes(_ starts: [Double]) -> Bool {
        guard starts.count > 3 else { return true }
        let sorted = starts.sorted()
        return !zip(sorted, sorted.dropFirst(sorted.count / 2)).contains { $1 - $0 < 0.25 }
    }

    /// The line playing at `time`, for synced lyrics.
    public func lineIndex(at time: Double) -> Int? {
        guard isSynced else { return nil }
        // Binary search: the last start at or before `time`.
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo == 0 ? nil : lo - 1
    }

    /// A millisecond over, as offset arithmetic can round a line's start just short
    public func lineIndex(at time: Double, offset: Double) -> Int? {
        lineIndex(at: time - offset + 0.001)
    }

    /// Stands in for a line through a break in the singing
    public static let breakNote = "♪"

    /// The line to show on its own at `index`, from `translations` where they have it, a note through a break.
    /// Nil if untimed.
    public func peekLine(at index: Int?, translations: [String]) -> String? {
        guard isSynced else { return nil }
        guard let index, lines.indices.contains(index), !Self.isBreak(lines[index]) else { return Self.breakNote }
        let translation = translations.indices.contains(index) ? translations[index] : ""
        return translation.isEmpty ? lines[index] : translation
    }

    /// A blank or ♪ line, a break in the singing
    public static func isBreak(_ line: String) -> Bool {
        !line.unicodeScalars.contains { $0.properties.isAlphabetic || $0.properties.numericType != nil }
    }

    /// How long a line counts as sung at most, in seconds.
    private static let lineSeconds = 5.0
    /// Sung spans closer than this are one, as a breath isn't a gap.
    private static let sungGap = 0.6

    /// Where they are sung, sorted and merged: word timing where present, else each line to its end, at most
    /// `lineSeconds` and never past the next line. Nil if untimed.
    public var sung: [Range<Double>]? { sungDetail?.spans }

    /// Sung spans, paired with whether each one ends on a real word timestamp.
    public var sungDetail: (spans: [Range<Double>], exactEnds: [Bool])? {
        guard isSynced else { return nil }
        var spans: [(start: Double, end: Double, exact: Bool)] = []
        spans.reserveCapacity(lines.count)
        var sorted = true
        var previousStart = -Double.infinity
        // Checked before they become ranges, which trap on an end before the start.
        func add(_ start: Double, _ end: Double, exact: Bool) {
            guard start.isFinite, end.isFinite, start < end else { return }
            if start < previousStart { sorted = false }
            previousStart = start
            spans.append((start, end, exact))
        }
        for (i, line) in lines.enumerated() {
            // Background vocals are sung too, so no fade cuts them
            if backgroundWords.indices.contains(i) {
                for word in backgroundWords[i] { add(word.start, word.end, exact: true) }
            }
            if words.indices.contains(i), !words[i].isEmpty {
                let lineWords = words[i]
                for word in lineWords.dropLast() { add(word.start, word.end, exact: true) }
                let last = lineWords[lineWords.count - 1]
                // Only an open Enhanced LRC final word falls back to `lineEnd(i)` past a normal syllable.
                let openHeld = ends.isEmpty && last.end - last.start > 1.5 && last.end == lineEnd(i)
                add(last.start, last.end, exact: !openHeld)
                continue
            }
            // A break still ends the line before
            guard !Self.isBreak(line) else { continue }
            add(starts[i], lineEnd(i), exact: false)
        }
        guard !spans.isEmpty else { return nil }
        if !sorted { spans.sort { $0.start < $1.start } }
        let capacity = min(spans.count, lines.count)
        var merged: [Range<Double>] = []
        var exactEnds: [Bool] = []
        merged.reserveCapacity(capacity)
        exactEnds.reserveCapacity(capacity)
        for (start, end, exact) in spans {
            if let last = merged.last, start - last.upperBound < Self.sungGap {
                if end > last.upperBound {
                    merged[merged.count - 1] = last.lowerBound..<end
                    exactEnds[exactEnds.count - 1] = exact
                } else if end == last.upperBound, exact {
                    exactEnds[exactEnds.count - 1] = true
                }
            } else {
                merged.append(start..<end)
                exactEnds.append(exact)
            }
        }
        return (merged, exactEnds)
    }

    /// Where synced line `i` stops: its end, at most `lineSeconds` and never past the next line
    public func lineEnd(_ i: Int) -> Double {
        let start = starts[i]
        let next = i + 1 < starts.count ? starts[i + 1] : .infinity
        // YouTube's ends often run on to the next line, across a break.
        let end = ends.count == lines.count && ends[i] > start ? ends[i] : .infinity
        return min(end, start + Self.lineSeconds, next)
    }
}
