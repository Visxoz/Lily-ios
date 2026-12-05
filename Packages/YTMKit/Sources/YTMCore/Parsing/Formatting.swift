import Foundation

/// The parsers read YouTube's English text only.
public enum Formatting {
    /// 225 → "3:45", 3725 → "1:02:05".
    public static func duration(_ seconds: Int) -> String {
        let seconds = max(seconds, 0)
        let (h, m, s) = (seconds / 3600, seconds / 60 % 60, seconds % 60)
        return h > 0 ? "\(h):\(twoDigits(m)):\(twoDigits(s))" : "\(m):\(twoDigits(s))"
    }

    /// Language only, so English says 1.2M like YouTube, not British 1.2m
    private static let appLocale = Locale(identifier: InnerTube.appLanguage)

    /// 1234567 → "1.2M", 312000 → "312K".
    static func compact(_ n: Int, locale: Locale = appLocale) -> String {
        let style = IntegerFormatStyle<Int>(locale: locale).notation(.compactName)
        let decimal = n.formatted(style.precision(.fractionLength(0...1)))
        // Three digits at most, as YouTube shows, units differ by locale
        guard decimal.count(where: \.isASCIIDigit) > 3 else { return decimal }
        return n.formatted(style.precision(.fractionLength(0)))
    }

    public static func songs(_ n: Int) -> String {
        String(localized: "\(n) songs")
    }

    public static func plays(_ n: Int) -> String {
        String(localized: "\(n) plays")
    }

    /// A total length in hours and minutes, rounded up to the minute, nil when nothing has a length
    static func totalTime(seconds total: Int) -> String? {
        guard total > 0 else { return nil }
        let minutes = (total + 59) / 60
        let units: Set<Duration.UnitsFormatStyle.Unit> = minutes >= 60 ? [.hours, .minutes] : [.minutes]
        return Duration.seconds(minutes * 60).formatted(.units(allowed: units, width: .condensedAbbreviated, zeroValueUnits: .show(length: 1)))
    }

    static func length(of tracks: [Track]) -> Int {
        tracks.reduce(0) { $0 + ($1.duration ?? 0) }
    }

    /// `items` then their length, as headers word a list
    static func counted(_ items: String, seconds: Int) -> String {
        totalTime(seconds: seconds).map { "\(items) • \($0)" } ?? items
    }

    static func songs(_ n: Int, seconds: Int) -> String {
        counted(songs(n), seconds: seconds)
    }

    /// `count` if YouTube gave it, else the tracks once the list is `whole`
    static func playlistMeta(count: Int?, tracks: [Track], whole: Bool = true) -> String {
        // Counting a partial list would undercount
        guard let n = count ?? (whole ? tracks.count : nil) else { return "" }
        return counted(tracks.areEpisodes ? String(localized: "\(n) episodes") : songs(n), seconds: length(of: tracks))
    }

    /// "3:45" or "1:02:05" → seconds; nil for any other text.
    static func seconds(_ text: String) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.dropFirst().allSatisfy({ $0.count == 2 }) else { return nil }
        var total = 0
        for part in parts {
            // Over six digits is no clock and could overflow
            guard (1...6).contains(part.count), part.allSatisfy(\.isASCIIDigit), let n = Int(part) else { return nil }
            total = total * 60 + n
        }
        return total
    }

    /// "1.66K subscribers" → 1660, "12,345 views" → 12345; nil without digits.
    static func count(_ text: String) -> Int? {
        var digits = "", words = "", exponent = 0
        var afterPoint = false, inNumber = false
        for c in text {
            if c.isASCIIDigit {
                digits.append(c)
                if afterPoint { exponent -= 1 }
                if !inNumber { words.append(" ") }
                inNumber = true
            } else if c == ".", !digits.isEmpty {
                afterPoint = true
            } else if c != "," {
                words += c.lowercased()
                inNumber = false
            }
        }
        guard let n = Int(digits) else { return nil }
        for word in words.split(separator: " ") {
            exponent += magnitudes[word] ?? 0
        }
        guard exponent >= 0 else { return nil }
        let (value, overflow) = n.multipliedReportingOverflow(by: Int(pow(10, Double(min(exponent, 18)))))
        return overflow || exponent > 18 ? nil : value
    }

    private static let magnitudes: [Substring: Int] = ["k": 3, "m": 6, "b": 9]

    /// A subtitle's "2024".
    static func isYear(_ text: String) -> Bool {
        text.count == 4 && Int(text) != nil
    }

    /// The first run of digits in `text`, as in "49 songs" or "2,024".
    static func number(_ text: String) -> Int? {
        let digits = text.drop { !$0.isASCIIDigit }.prefix { $0.isASCIIDigit || $0 == "," }.filter(\.isASCIIDigit)
        return Int(digits)
    }

    private static func twoDigits(_ n: Int) -> String {
        n < 10 ? "0\(n)" : "\(n)"
    }
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
