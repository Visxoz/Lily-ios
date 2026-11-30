import Foundation
import NaturalLanguage

/// On-device language and romanisation where lyrics lack their own
public enum LyricsReading {
    /// Decided once per song
    public enum Romaniser: Sendable {
        /// Word by word, as the transform reads kanji as Mandarin
        case japanese
        case transliterated
    }

    /// Enough to tell a language by
    private static let sample = 1_000
    /// Without the marks Chinese lyrics borrow
    private static let kana: [ClosedRange<UInt32>] = [
        0x3041...0x309F, 0x30A1...0x30FA, 0x30FD...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF6F, 0xFF71...0xFF9D,
    ]
    private static let han: [ClosedRange<UInt32>] = [0x3400...0x4DBF, 0x4E00...0x9FFF]
    /// Scripts that transliterate well, Han as Mandarin
    private static let transliterable: [ClosedRange<UInt32>] =
        [0x0370...0x03FF, 0x0400...0x058F, 0x10A0...0x10FF, 0x1100...0x11FF, 0x1F00...0x1FFF, 0x3130...0x318F, 0xAC00...0xD7AF]
        + han

    /// The main sung language, nil if unclear
    public static func language(of lines: [String]) -> Locale.Language? {
        let recogniser = NLLanguageRecognizer()
        recogniser.processString(String(lines.filter { !Lyrics.isBreak($0) }.joined(separator: "\n").prefix(sample)))
        guard let found = recogniser.dominantLanguage, found != .undetermined else { return nil }
        return Locale.Language(identifier: found.rawValue)
    }

    /// By any line's script, so a mostly English song still romanises, nil for Latin
    public static func romaniser(for lines: [String], in language: Locale.Language?) -> Romaniser? {
        let scalars = lines.lazy.flatMap(\.unicodeScalars).map(\.value)
        let code = language?.languageCode?.identifier
        // Kana in Chinese are style, kanji alone are Japanese only if detected so
        if (code != "zh" && scalars.contains(where: { within(kana, $0) }))
            || (code == "ja" && scalars.contains(where: { within(han, $0) }))
        {
            return .japanese
        }
        return scalars.contains { within(transliterable, $0) } ? .transliterated : nil
    }

    /// Empty where a line is already Latin or a break
    public static func romanised(_ lines: [String], by romaniser: Romaniser) -> [String] {
        // One per song, as each is costly
        let tokenizer =
            romaniser == .japanese
            ? CFStringTokenizerCreate(
                nil, "" as CFString, CFRange(location: 0, length: 0),
                kCFStringTokenizerUnitWordBoundary | kCFStringTokenizerAttributeLatinTranscription,
                Locale(identifier: "ja") as CFLocale) : nil
        return lines.map { line in
            guard !line.utf8.allSatisfy({ $0 < 0x80 }) else { return "" }
            let latin =
                romaniser == .japanese && readsInJapanese(line)
                ? tokenizer.map { japanese(line, with: $0) } ?? line : line.applyingTransform(.toLatin, reverse: false) ?? line
            return latin == line ? "" : latin
        }
    }

    /// Each distinct sung line once, for translating
    public static func translatable(_ lines: [String]) -> [String] {
        var seen = Set<String>()
        return lines.filter { !Lyrics.isBreak($0) && seen.insert($0).inserted }
    }

    /// `translatable`'s answers for every line, empty where unchanged, nil on a count mismatch
    public static func translations(_ answers: [String], for lines: [String]) -> [String]? {
        let asked = translatable(lines)
        guard answers.count == asked.count else { return nil }
        let answered = Dictionary(uniqueKeysWithValues: zip(asked, answers))
        return lines.map { line in
            guard let answer = answered[line] else { return "" }
            return answer.trimmingCharacters(in: .whitespaces) == line.trimmingCharacters(in: .whitespaces) ? "" : answer
        }
    }

    private static func within(_ ranges: [ClosedRange<UInt32>], _ scalar: UInt32) -> Bool {
        ranges.contains { $0.contains(scalar) }
    }

    /// Kana or kanji, the only text readings change
    private static func readsInJapanese(_ text: String) -> Bool {
        text.unicodeScalars.contains { within(kana, $0.value) || within(han, $0.value) }
    }

    /// Words spaced apart, the rest as written
    private static func japanese(_ line: String, with tokenizer: CFStringTokenizer) -> String {
        let text = line as NSString
        CFStringTokenizerSetString(tokenizer, text as CFString, CFRange(location: 0, length: text.length))
        var read = ""
        var afterWord = false
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let token = text.substring(with: NSRange(location: range.location, length: range.length))
            // English words keep their own spelling
            let latin =
                readsInJapanese(token)
                ? CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String : nil
            let word = !Lyrics.isBreak(token)
            if word, afterWord { read += " " }
            read += latin ?? token
            afterWord = word
        }
        return read
    }
}
