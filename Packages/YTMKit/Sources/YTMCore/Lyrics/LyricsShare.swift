/// Lines picked to share as one run, and how its video is timed
extension Lyrics {
    public static let maxShared = 5
    /// Before the first line and after the last, so the clip neither starts nor stops mid word
    static let clipLead = 0.5, clipTail = 1.5
    /// Longer clips are cut, as stories and chats cap them
    static let clipCap = 30.0

    /// The lines a share can pick, as a break can't be
    public var pickable: [Int] { lines.indices.filter { !Self.isBreak(lines[$0]) } }

    /// Where a pick starts: line `current`, in a break the next sung line, past the last that one
    public func pickStart(at current: Int?) -> Int? {
        let pickable = pickable
        return pickable.first { $0 >= current ?? 0 } ?? pickable.last
    }

    /// Tapping `index` with `run` picked: an end drops off, the next line either side joins up to `maxShared`, any other
    /// starts afresh. Breaks are skipped and never counted, a tap on one changes nothing
    public func picking(_ index: Int, in run: ClosedRange<Int>) -> ClosedRange<Int> {
        let pickable = pickable
        guard let tapped = pickable.firstIndex(of: index) else { return run }
        guard let low = pickable.firstIndex(of: run.lowerBound), let high = pickable.firstIndex(of: run.upperBound) else {
            return index...index
        }
        let picked: ClosedRange<Int> =
            if low < high, tapped == low { tapped + 1...high }
            else if low < high, tapped == high { low...tapped - 1 }
            else if tapped == low - 1 { tapped...min(high, tapped + Self.maxShared - 1) }
            else if tapped == high + 1 { max(low, tapped - Self.maxShared + 1)...tapped }
            else { tapped...tapped }
        return pickable[picked.lowerBound]...pickable[picked.upperBound]
    }

    /// Song seconds a synced run's video spans, from just before its first line to just after its last, at most `clipCap`
    public func clip(_ run: ClosedRange<Int>) -> Range<Double>? {
        let sung = pickable.filter(run.contains)
        guard isSynced, let first = sung.first, let last = sung.last else { return nil }
        let start = max(0, starts[first] - Self.clipLead)
        let end = (timedWords(last).map(\.end).max() ?? lineEnd(last)) + Self.clipTail
        // Never empty, even from words timed before their line
        return start..<min(max(end, start + Self.clipTail), start + Self.clipCap)
    }

    /// Synced line `i`'s words, else its text spread over its time by length, so a line timed whole still fills across
    public func timedWords(_ i: Int) -> [Word] {
        if words.indices.contains(i), !words[i].isEmpty { return words[i] }
        return Self.spread(lines[i], from: starts[i], to: lineEnd(i))
    }

    /// Words keep the space after them, a line without spaces such as Japanese goes letter by letter
    static func spread(_ line: String, from start: Double, to end: Double) -> [Word] {
        let spaced = line.contains(where: \.isWhitespace)
        var pieces: [String] = []
        for character in line {
            if let last = pieces.last?.last, spaced, !last.isWhitespace || character.isWhitespace {
                pieces[pieces.count - 1].append(character)
            } else {
                pieces.append(String(character))
            }
        }
        let total = Double(line.count), span = end - start
        var done = 0
        return pieces.map { piece in
            let from = start + span * Double(done) / total
            done += piece.count
            return Word(text: piece, start: from, end: start + span * Double(done) / total)
        }
    }
}
