import Foundation

extension Lyrics {
    /// Censored words such as "f**k" or "****" filled in from `donors` that agree with these lyrics, timing kept.
    /// A word's only filled where a real neighbour on the line matches and every donor that fits says the same.
    func uncensored(from donors: [Lyrics]) -> Lyrics {
        guard refills.isEmpty, lines.contains(where: { $0.contains("*") }) else { return self }
        let donorLines = donors.filter { $0 != self && LyricsMatch.agrees(self, $0) }.flatMap { $0.lines.map(Censor.words) }
        guard !donorLines.isEmpty else { return self }
        var result = self
        for (index, line) in lines.enumerated() where line.contains("*") {
            guard let text = Censor.filled(line, from: donorLines), result.patch(index, to: text) else { continue }
            result.refills[index] = line
        }
        result.filled = !result.refills.isEmpty
        return result
    }

    /// Swaps each refilled line for its other form, so the lines show the filled-in words or the censored ones
    public func filling(_ on: Bool) -> Lyrics {
        guard on != filled, !refills.isEmpty else { return self }
        var swapped = self
        for (index, other) in refills {
            if swapped.patch(index, to: other) { swapped.refills[index] = lines[index] }
        }
        swapped.filled = on
        return swapped
    }

    /// Same-length text in place of a line, its words rewritten letter for letter so their timing stays put
    private mutating func patch(_ index: Int, to text: String) -> Bool {
        // A save read back from disk is checked too, not trusted
        guard lines.indices.contains(index), text.count == lines[index].count else { return false }
        if words.indices.contains(index), !words[index].isEmpty {
            // Only words that spell the line, else they'd come apart from it
            guard words[index].map(\.text).joined() == lines[index], words[index].reduce(0, { $0 + $1.text.count }) == text.count
            else { return false }
            var rest = text[...]
            for word in words[index].indices {
                let count = words[index][word].text.count
                words[index][word].text = String(rest.prefix(count))
                rest = rest.dropFirst(count)
            }
        }
        lines[index] = text
        return true
    }
}

/// Words masked with asterisks, and the words that fit them
private enum Censor {
    /// A slice of the line, folded once whole and letter by letter so comparing it never folds again
    struct Word {
        let text: Substring
        let folded: String
        let letters: [String]
        let isMask: Bool

        init(_ text: Substring) {
            self.text = text
            folded = LyricsMatch.folded(text)
            letters = text.map { LyricsMatch.folded(String($0)) }
            isMask = letters.count > 1 && text.contains("*")
        }
    }

    /// A line's words without the punctuation round them, asterisks kept
    static func words(_ line: String) -> [Word] {
        line.split(whereSeparator: \.isWhitespace).compactMap { word in
            guard let first = word.firstIndex(where: isKept), let last = word.lastIndex(where: isKept) else { return nil }
            return Word(word[first...last])
        }
    }

    /// The line with every mask a donor fills, nil when none is
    static func filled(_ line: String, from donors: [[Word]]) -> String? {
        let ours = words(line)
        var text = "", copied = line.startIndex
        for (index, mask) in ours.enumerated() where mask.isMask {
            guard let fill = Self.fill(at: index, in: ours, from: donors) else { continue }
            text += line[copied..<mask.text.startIndex]
            text += String(zip(mask.text, fill).map { $0 == "*" ? $1 : $0 })
            copied = mask.text.endIndex
        }
        return copied == line.startIndex ? nil : text + line[copied...]
    }

    /// The one word every agreeing donor line has where the mask is, nil if they differ or none fits
    private static func fill(at index: Int, in ours: [Word], from donors: [[Word]]) -> Substring? {
        let before = index > 0 ? ours[index - 1] : nil, after = index + 1 < ours.count ? ours[index + 1] : nil
        // A neighbour that's masked too proves nothing, so a line of only masks stays as it is
        guard before?.isMask == false || after?.isMask == false else { return nil }
        var found: Word?
        for theirs in donors {
            for at in theirs.indices where fits(ours[index], theirs[at]) {
                let left = before.map { at > 0 && same($0, theirs[at - 1]) } ?? (at == 0)
                let right = after.map { at + 1 < theirs.count && same($0, theirs[at + 1]) } ?? (at + 1 == theirs.count)
                guard left, right else { continue }
                if let kept = found, kept.folded != theirs[at].folded { return nil }
                found = theirs[at]
            }
        }
        return found?.text
    }

    private static func isKept(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "*"
    }

    /// As long, with letters for the asterisks and the letters the mask shows
    private static func fits(_ mask: Word, _ word: Word) -> Bool {
        guard word.letters.count == mask.letters.count, !word.text.contains("*") else { return false }
        return zip(mask.text, word.text).enumerated().allSatisfy { at, pair in
            pair.0 == "*" ? pair.1.isLetter : mask.letters[at] == word.letters[at]
        }
    }

    private static func same(_ ours: Word, _ theirs: Word) -> Bool {
        ours.isMask ? fits(ours, theirs) : ours.folded == theirs.folded
    }
}
