import Foundation

/// Whole days by the phone's calendar, the first through the last
public struct ReplayDays: Hashable, Sendable {
    struct Slot: Hashable, Sendable {
        let month: ReplayMonth
        /// Days of the month, counted from one
        let days: ClosedRange<Int>
    }

    /// The first day's midnight
    public let from: Date
    /// The last day's midnight
    public let through: Date
    /// The first day's number, the rest run on from it
    let first: Int
    /// Oldest first
    let slots: [Slot]

    /// Either way round, nil should the calendar fail
    public init?(from: Date, through: Date, calendar: Calendar) {
        let start = calendar.startOfDay(for: min(from, through))
        let end = calendar.startOfDay(for: max(from, through))
        let parts = calendar.dateComponents([.year, .month, .day], from: start)
        guard let first = ReplayStats.dayNumber(year: parts.year, month: parts.month, day: parts.day, calendar: calendar) else { return nil }
        var slots: [Slot] = []
        var day = start
        while day <= end {
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            let closing = calendar.isDate(end, equalTo: day, toGranularity: .month)
                ? calendar.component(.day, from: end) : calendar.range(of: .day, in: .month, for: day)?.last
            guard let opening = parts.day, let closing, let month = calendar.dateInterval(of: .month, for: day) else { return nil }
            slots.append(Slot(month: ReplayMonth(parts), days: opening...max(opening, closing)))
            day = month.end
        }
        self.from = start
        self.through = end
        self.first = first
        self.slots = slots
    }
}

extension ReplayStats {
    /// The start of the oldest month Replay keeps
    public static func oldestKept(now: Date, calendar: Calendar) -> Date {
        let month = calendar.dateInterval(of: .month, for: now)?.start ?? now
        return calendar.date(byAdding: .month, value: 1 - monthLimit, to: month) ?? month
    }

    /// Anchors day numbers once for a calendar, using civil-day arithmetic on Gregorian calendars to skip ICU lookups
    struct DayEpoch {
        private let calendar: Calendar
        private let start: Date
        private let gregorianOrigin: Int?

        init(_ calendar: Calendar) {
            self.calendar = calendar
            let start = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
            self.start = start
            if calendar.identifier == .gregorian {
                let parts = calendar.dateComponents([.year, .month, .day], from: start)
                if let year = parts.year, let month = parts.month, let day = parts.day {
                    gregorianOrigin = Self.civilDays(year: year, month: month, day: day)
                } else {
                    gregorianOrigin = nil
                }
            } else {
                gregorianOrigin = nil
            }
        }

        func dayNumber(year: Int?, month: Int?, day: Int?) -> Int? {
            if let origin = gregorianOrigin, let year, let month, let day,
               (1...12).contains(month), (1...Self.daysInMonth(year: year, month: month)).contains(day) {
                let civil = Self.civilDays(year: year, month: month, day: day)
                // Negative intervals truncate toward zero in Calendar, so only days from the epoch onward match
                if civil >= origin { return civil - origin }
            }
            return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))
                .flatMap { calendar.dateComponents([.day], from: start, to: $0).day }
        }

        private static func daysInMonth(year: Int, month: Int) -> Int {
            switch month {
            case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
            case 4, 6, 9, 11: 30
            default: 31
            }
        }

        private static func civilDays(year: Int, month: Int, day: Int) -> Int {
            let y = month <= 2 ? year - 1 : year
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            return era * 146_097 + doe - 719_468
        }
    }

    /// Days since a fixed midnight to midday, so a run crosses months and years and a clock change moves none
    static func dayNumber(year: Int?, month: Int?, day: Int?, calendar: Calendar) -> Int? {
        DayEpoch(calendar).dayNumber(year: year, month: month, day: day)
    }

    /// Time from the months' days, songs only while every day's detail is whole
    func summary(of range: ReplayDays, top count: Int) -> ReplaySummary {
        let numbers = range.first..<(range.first + range.slots.reduce(0) { $0 + $1.days.count })
        // A file can't hold a day twice, but one that does mustn't trap
        let kept = Dictionary(daily.lazy.filter { numbers.contains($0.key) }.map { ($0.key, $0) }) { held, _ in held }
        var seconds = 0
        var whole = true
        var number = range.first
        for slot in range.slots {
            let days = months.first { $0.key == slot.month }?.days ?? []
            for day in slot.days {
                let heard = days.indices.contains(day - 1) ? days[day - 1] : 0
                seconds += heard
                // A pruned day, or one from before songs were kept by day
                if heard != kept[number]?.total.seconds ?? 0 { whole = false }
                number += 1
            }
        }
        guard whole else {
            return ReplaySummary(minutes: Self.minutes(seconds), plays: 0, songs: [], topSongPlays: 0, artists: [], albums: [], partial: true)
        }
        var songs: [String: Tally] = [:]
        var total = Tally()
        for day in kept.values {
            total += day.total
            for (id, tally) in day.songs { songs[id, default: Tally()] += tally }
        }
        return summary(songs, total: total, top: count)
    }
}
