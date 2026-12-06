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

    /// YouTube's English episode date or length in the app's language, other text as it is
    static func episodeText(_ text: String, locale: Locale = appLocale) -> String {
        guard locale.language.languageCode != .english, let first = text.first else { return text }
        let reworded = if !first.isASCIIDigit { episodeDate(text, locale) } else if text.hasSuffix(" ago") { episodeAge(text, locale) } else { episodeLength(text, locale) }
        return reworded ?? text
    }

    /// "24 min", "1 hr 5 min"
    private static func episodeLength(_ text: String, _ locale: Locale) -> String? {
        let words = text.split(separator: " ")
        guard words.count.isMultiple(of: 2) else { return nil }
        var minutes = 0
        for i in stride(from: 0, to: words.count, by: 2) {
            // Four digits at most, so it can't overflow
            guard words[i].count <= 4, words[i].allSatisfy(\.isASCIIDigit), let n = Int(words[i]) else { return nil }
            switch words[i + 1] {
            case "hr": minutes += n * 60
            case "min": minutes += n
            default: return nil
            }
        }
        return Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .condensedAbbreviated).locale(locale))
    }

    /// "2d ago", minutes left alone as "m" could be months
    private static func episodeAge(_ text: String, _ locale: Locale) -> String? {
        guard let then = age(text, now: .now) else { return nil }
        // Pinned, so 4w ago stays weeks
        let style = Date.RelativeFormatStyle(allowedFields: [then.field], presentation: .numeric, unitsStyle: .abbreviated, locale: locale, calendar: gregorian)
        return then.date.formatted(style)
    }

    /// When an age like 2d ago was, with the unit it counts in
    private static func age(_ text: String, now: Date) -> (date: Date, field: Date.RelativeFormatStyle.Field)? {
        guard text.hasSuffix(" ago") else { return nil }
        let amount = text.dropLast(4)
        let digits = amount.prefix(while: \.isASCIIDigit)
        guard digits.count <= 4, let n = Int(digits) else { return nil }
        let unit: (Calendar.Component, Date.RelativeFormatStyle.Field)? = switch amount.dropFirst(digits.count) {
        case "h": (.hour, .hour)
        case "d": (.day, .day)
        case "w": (.weekOfYear, .week)
        case "mo": (.month, .month)
        case "y": (.year, .year)
        default: nil
        }
        guard let unit, let date = gregorian.date(byAdding: unit.0, value: -n, to: now) else { return nil }
        return (date, unit.1)
    }

    /// The day of YouTube's English episode date or age, nil for other text
    static func episodeDay(_ text: String, now: Date = .now) -> Date? {
        // To the day, so a refresh the same day reads the same
        if let then = age(text, now: now) { return gregorian.startOfDay(for: then.date) }
        guard text.first?.isASCIIDigit == false, text.last?.isASCIIDigit == true else { return nil }
        if text.contains(",") { return try? Date(text, strategy: dated) }
        // Yearless means this year, else last year for a date still to come, a day's slack for time zones
        let year = gregorian.component(.year, from: now)
        guard let date = try? Date("\(text), \(year)", strategy: dated) else { return nil }
        return date.timeIntervalSince(now) > 86_400 ? gregorian.date(byAdding: .year, value: -1, to: date) : date
    }

    /// Gregorian in GMT as YouTube's dates are, so no time zone, daylight saving or calendar moves a day
    private static let gregorian = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    /// Strict, so a date like Nov 31 is left alone, not rolled over
    private static let dated = Date.ParseStrategy(
        format: "\(month: .abbreviated) \(day: .defaultDigits), \(year: .defaultDigits)", locale: Locale(identifier: "en_US_POSIX"),
        timeZone: .gmt, calendar: gregorian, isLenient: false
    )

    /// "Nov 25" or "Nov 14, 2025"
    private static func episodeDate(_ text: String, _ locale: Locale) -> String? {
        guard text.last?.isASCIIDigit == true else { return nil }
        let hasYear = text.contains(",")
        // A leap year, so a yearless Feb 29 parses
        guard let date = try? Date(hasYear ? text : text + ", 2000", strategy: dated) else { return nil }
        let style = Date.FormatStyle(locale: locale, calendar: gregorian, timeZone: .gmt).month(.abbreviated).day()
        return date.formatted(hasYear ? style.year() : style)
    }

    public static func songs(_ n: Int) -> String {
        String(localized: "\(n) songs")
    }

    public static func plays(_ n: Int) -> String {
        String(localized: "\(n) plays")
    }

    public static func fileSize(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file))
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
