import Foundation
import Synchronization

public enum Formatting {
    /// 225 → "3:45", 3725 → "1:02:05".
    public static func duration(_ seconds: Int) -> String {
        let seconds = max(seconds, 0)
        let (h, m, s) = (seconds / 3600, seconds / 60 % 60, seconds % 60)
        if h == 0 {
            return String(unsafeUninitializedCapacity: 5) { buf in
                var i = 0
                if m >= 10 {
                    buf[i] = UInt8(48 + m / 10)
                    i += 1
                }
                buf[i] = UInt8(48 + m % 10)
                buf[i + 1] = UInt8(ascii: ":")
                buf[i + 2] = UInt8(48 + s / 10)
                buf[i + 3] = UInt8(48 + s % 10)
                return i + 4
            }
        }
        return "\(h):\(twoDigits(m)):\(twoDigits(s))"
    }

    /// Language only, so English says 1.2M like YouTube, not British 1.2m
    private static let appLocale = Locale(identifier: InnerTube.appLanguage)
    private static let compactDecimalStyle = compactStyle(appLocale, .fractionLength(0...1))
    private static let compactWholeStyle = compactStyle(appLocale, .fractionLength(0))
    private static let hoursMinutesStyle = Duration.UnitsFormatStyle(allowedUnits: [.hours, .minutes], width: .condensedAbbreviated, zeroValueUnits: .show(length: 1))
    private static let minutesOnlyStyle = Duration.UnitsFormatStyle(allowedUnits: [.minutes], width: .condensedAbbreviated, zeroValueUnits: .show(length: 1))

    /// 1234567 → "1.2M", 312000 → "312K".
    static func compact(_ n: Int, locale: Locale = appLocale) -> String {
        let cached = locale == appLocale
        let decimal = n.formatted(cached ? compactDecimalStyle : compactStyle(locale, .fractionLength(0...1)))
        // Three digits at most, as YouTube shows, units differ by locale
        guard decimal.count(where: \.isASCIIDigit) > 3 else { return decimal }
        return n.formatted(cached ? compactWholeStyle : compactStyle(locale, .fractionLength(0)))
    }

    private static func compactStyle(_ locale: Locale, _ precision: NumberFormatStyleConfiguration.Precision) -> IntegerFormatStyle<Int> {
        IntegerFormatStyle<Int>(locale: locale).notation(.compactName).precision(precision)
    }

    static func episodeText(_ text: String, language: String = InnerTube.english, locale: Locale = appLocale) -> String {
        guard language == InnerTube.english, locale.language.languageCode != .english, let first = text.first else { return text }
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

    private static func relativeAge(
        _ text: String, language: String, now: Date
    ) -> (date: Date, field: Date.RelativeFormatStyle.Field)? {
        guard let unit = YouTubeLocale.relativeUnit(in: text, language: language),
              let date = gregorian.date(byAdding: unit.component, value: -unit.amount, to: now)
        else { return nil }
        return (date, unit.field)
    }

    private static func episodeAge(_ text: String, _ locale: Locale) -> String? {
        guard let age = relativeAge(text, language: InnerTube.english, now: .now) else { return nil }
        let style = Date.RelativeFormatStyle(allowedFields: [age.field], presentation: .numeric, unitsStyle: .abbreviated, locale: locale, calendar: gregorian)
        return age.date.formatted(style)
    }

    static func episodeDay(_ text: String, language: String = InnerTube.english, now: Date = .now) -> Date? {
        guard text.contains(where: \.isASCIIDigit) else { return nil }
        if let age = relativeAge(text, language: language, now: now) {
            return gregorian.startOfDay(for: age.date)
        }
        if language == InnerTube.english {
            guard text.first?.isASCIIDigit == false, text.last?.isASCIIDigit == true else { return nil }
            if text.contains(",") { return try? Date(text, strategy: dated) }
            guard let anchored = try? Date("\(text), 2000", strategy: dated) else { return nil }
            let md = gregorian.dateComponents([.month, .day], from: anchored)
            guard let month = md.month, let day = md.day else { return nil }
            return resolveYearless(month: month, day: day, now: now)
        }
        enum CacheResult: Sendable {
            case hit((date: Date, hasYear: Bool)?)
            case miss
        }
        let lookup: CacheResult = formatterCache.withLock { cache in
            guard let entry = cache, entry.language == language else { return .miss }
            return .hit(parseLocalizedDate(text, dated: entry.dated, yearless: entry.yearless))
        }
        let parsed: (date: Date, hasYear: Bool)?
        switch lookup {
        case .hit(let result):
            parsed = result
        case .miss:
            let built = makeDateFormatters(language: language)
            parsed = parseLocalizedDate(text, dated: built.dated, yearless: built.yearless)
            formatterCache.withLock { cache in
                cache = (language, built.dated, built.yearless)
            }
        }
        guard let parsed else { return nil }
        if parsed.hasYear { return parsed.date }
        let md = gregorian.dateComponents([.month, .day], from: parsed.date)
        guard let month = md.month, let day = md.day else { return nil }
        return resolveYearless(month: month, day: day, now: now)
    }

    private static func resolveYearless(month: Int, day: Int, now: Date) -> Date? {
        let currentYear = gregorian.component(.year, from: now)
        for y in [currentYear + 1, currentYear, currentYear - 1] {
            let comps = DateComponents(year: y, month: month, day: day)
            guard comps.isValidDate(in: gregorian),
                  let date = gregorian.date(from: comps),
                  date.timeIntervalSince(now) <= 86_400
            else { continue }
            return date
        }
        return nil
    }

    private static func makeDateFormatter(locale: Locale) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = gregorian
        formatter.timeZone = .gmt
        formatter.locale = locale
        formatter.isLenient = false
        return formatter
    }

    private static func makeDateFormatters(language: String) -> (dated: [DateFormatter], yearless: DateFormatter) {
        let locale = Locale(identifier: language)
        let medium = makeDateFormatter(locale: locale)
        medium.dateStyle = .medium
        medium.timeStyle = .none
        var dated = [medium]
        if let template = DateFormatter.dateFormat(fromTemplate: "yMMMd", options: 0, locale: locale),
           template != medium.dateFormat {
            let templated = makeDateFormatter(locale: locale)
            templated.dateFormat = template
            dated.append(templated)
        }
        let yearless = makeDateFormatter(locale: locale)
        yearless.defaultDate = leapYearAnchor
        yearless.dateFormat = DateFormatter.dateFormat(fromTemplate: "MMMd", options: 0, locale: locale)
        return (dated, yearless)
    }

    private static func parseLocalizedDate(
        _ text: String, dated: [DateFormatter], yearless: DateFormatter
    ) -> (date: Date, hasYear: Bool)? {
        func match(_ candidate: String) -> (date: Date, hasYear: Bool)? {
            for formatter in dated {
                if let date = formatter.date(from: candidate) { return (date, true) }
            }
            if let date = yearless.date(from: candidate) { return (date, false) }
            return nil
        }
        if let hit = match(text) { return hit }
        let plain = text.contains(where: \.isNonBreakingSpace)
            ? String(text.map { $0.isNonBreakingSpace ? " " : $0 })
            : text
        if plain != text, let hit = match(plain) { return hit }
        if plain.hasSuffix(" г.") {
            let prefix = plain.dropLast(3)
            let narrow = "\(prefix)\u{202F}г."
            if narrow != text, let hit = match(narrow) { return hit }
            let nbsp = "\(prefix)\u{00A0}г."
            if nbsp != text, let hit = match(nbsp) { return hit }
        }
        if plain.contains(". ") {
            let withoutDots = plain.replacingOccurrences(of: ". ", with: " ")
            if withoutDots != plain, let hit = match(withoutDots) { return hit }
        }
        return nil
    }

    private static let leapYearAnchor = gregorian.date(from: DateComponents(year: 2000, month: 1, day: 1))
    private static let formatterCache = Mutex<(language: String, dated: [DateFormatter], yearless: DateFormatter)?>(nil)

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

    /// A card's subtitle with the count `songs` wrote in it moved by `change`, never below none, nil without one
    public static func recountSongs(_ subtitle: String, by change: Int) -> String? {
        var parts = subtitle.split(separator: " • ", omittingEmptySubsequences: false).map(String.init)
        for (at, part) in parts.enumerated() {
            guard let n = number(part), songs(n) == part else { continue }
            parts[at] = songs(max(0, n + change))
            return parts.joined(separator: " • ")
        }
        return nil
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
        return Duration.seconds(minutes * 60).formatted(minutes >= 60 ? hoursMinutesStyle : minutesOnlyStyle)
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
        // A partial list's own count or time would undercount
        guard let n = count ?? (whole ? tracks.count : nil) else { return "" }
        return counted(tracks.areEpisodes ? String(localized: "\(n) episodes") : songs(n), seconds: whole ? length(of: tracks) : 0)
    }

    static func seconds(_ text: String) -> Int? {
        let utf8 = text.utf8
        guard utf8.contains(UInt8(ascii: ":")) else { return nil }
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end, isASCIIWhitespace(utf8[start]) {
            utf8.formIndex(after: &start)
        }
        while end > start {
            let prev = utf8.index(before: end)
            guard isASCIIWhitespace(utf8[prev]) else { break }
            end = prev
        }
        guard start < end else { return nil }
        var total = 0
        var parts = 0
        var partValue = 0
        var partDigits = 0
        var i = start
        while i < end {
            let b = utf8[i]
            if b == UInt8(ascii: ":") {
                guard parts < 2, parts == 0 ? (1...6).contains(partDigits) : partDigits == 2 else { return nil }
                total = total * 60 + partValue
                parts += 1
                partValue = 0
                partDigits = 0
            } else if b >= 48 && b <= 57 {
                guard partDigits < 6 else { return nil }
                partValue = partValue * 10 + Int(b - 48)
                partDigits += 1
            } else {
                return nil
            }
            utf8.formIndex(after: &i)
        }
        guard parts == 1 || parts == 2, partDigits == 2 else { return nil }
        return total * 60 + partValue
    }

    static func count(_ text: String, language: String = InnerTube.english) -> Int? {
        guard var i = text.firstIndex(where: \.isASCIIDigit) else { return nil }
        if i > text.startIndex, text[text.index(before: i)] == "-" { return nil }
        let rule = YouTubeLocale.compactNumberRule(for: language)
        guard var value = scanGroupedInteger(
            text, from: &i, excludingDecimal: rule.decimal, allowSpaceGrouping: rule.decimal == ","
        ) else { return nil }
        let end = text.endIndex
        var exponent = 0
        if i < end, text[i] == rule.decimal {
            let next = text.index(after: i)
            if next < end, text[next].isASCIIDigit {
                i = next
                while i < end, text[i].isASCIIDigit {
                    guard appendDigit(text[i], to: &value) else { return nil }
                    exponent -= 1
                    text.formIndex(after: &i)
                }
            }
        }
        if hasUnconsumedDecimal(text, at: i) { return nil }
        while i < end, text[i] == " " || text[i].isNonBreakingSpace {
            text.formIndex(after: &i)
        }
        if i < end {
            let first = text[i]
            if !first.isASCII, let unit = rule.units[String(first)] {
                exponent += unit
            } else if first.isLetter {
                let start = i
                while i < end, text[i].isLetter {
                    text.formIndex(after: &i)
                }
                if let unit = rule.units[text[start..<i].lowercased()] {
                    exponent += unit
                }
            }
        }
        guard exponent >= 0, exponent <= 18 else { return nil }
        for _ in 0..<exponent {
            let (scaled, overflow) = value.multipliedReportingOverflow(by: 10)
            if overflow { return nil }
            value = scaled
        }
        return value
    }

    static func year(_ text: String) -> Int? {
        var body = text[...].trimmed
        if body.last == "年" || body.last == "년" { body = body.dropLast() }
        guard body.utf8.count == 4, body.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
        return Int(body)
    }

    static func number(_ text: String) -> Int? {
        guard var i = text.firstIndex(where: \.isASCIIDigit) else { return nil }
        if i > text.startIndex, text[text.index(before: i)] == "-" { return nil }
        guard let value = scanGroupedInteger(text, from: &i) else { return nil }
        if hasUnconsumedDecimal(text, at: i) { return nil }
        return value
    }

    private static func hasUnconsumedDecimal(_ text: String, at i: String.Index) -> Bool {
        guard i < text.endIndex, text[i] == "." || text[i] == "," else { return false }
        let next = text.index(after: i)
        return next < text.endIndex && text[next].isASCIIDigit
    }

    private static func scanGroupedInteger(
        _ text: String, from i: inout String.Index,
        excludingDecimal decimal: Character? = nil,
        allowSpaceGrouping: Bool = false
    ) -> Int? {
        let end = text.endIndex
        var value = 0
        while i < end, text[i].isASCIIDigit {
            guard appendDigit(text[i], to: &value) else { return nil }
            text.formIndex(after: &i)
        }
        while i < end, text[i] != decimal, isGroupingSeparator(text[i], allowSpace: allowSpaceGrouping) {
            let d1 = text.index(after: i)
            guard d1 < end, text[d1].isASCIIDigit else { break }
            let d2 = text.index(after: d1)
            guard d2 < end, text[d2].isASCIIDigit else { break }
            let d3 = text.index(after: d2)
            guard d3 < end, text[d3].isASCIIDigit else { break }
            let after = text.index(after: d3)
            guard after == end || !text[after].isASCIIDigit else { break }
            guard appendDigit(text[d1], to: &value),
                  appendDigit(text[d2], to: &value),
                  appendDigit(text[d3], to: &value)
            else { return nil }
            i = after
        }
        return value
    }

    private static func appendDigit(_ c: Character, to value: inout Int) -> Bool {
        guard let d = c.asciiDigitValue else { return false }
        let (scaled, o1) = value.multipliedReportingOverflow(by: 10)
        let (next, o2) = scaled.addingReportingOverflow(d)
        guard !o1, !o2 else { return false }
        value = next
        return true
    }

    private static func isGroupingSeparator(_ c: Character, allowSpace: Bool = false) -> Bool {
        c == "," || c == "." || c.isNonBreakingSpace || (allowSpace && c == " ")
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func twoDigits(_ n: Int) -> String {
        n < 10 ? "0\(n)" : "\(n)"
    }
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }

    var isNonBreakingSpace: Bool { self == "\u{00A0}" || self == "\u{202F}" }

    var asciiDigitValue: Int? {
        guard isASCII, let value = asciiValue, value >= 48, value <= 57 else { return nil }
        return Int(value - 48)
    }
}

extension Substring {
    /// Less any leading and trailing whitespace, newlines included
    var trimmed: Substring {
        var value = self
        while value.first?.isWhitespace == true { value = value.dropFirst() }
        while value.last?.isWhitespace == true { value = value.dropLast() }
        return value
    }
}
