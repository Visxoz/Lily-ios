import Foundation

extension ReplayStats {
    struct YearGrid {
        private static let gregorianMonths = Array(1...12)
        private static let commonMonthCounts = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        private static let leapMonthCounts = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        private static let commonMonthOffsets = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334]
        private static let leapMonthOffsets = [0, 31, 60, 91, 121, 152, 182, 213, 244, 274, 305, 335]

        let year: Int
        let jan1: Date
        let nextJan1: Date
        let daysInYear: Int
        let jan1DayNumber: Int?
        let jan1WeekdayOffset: Int
        let weekCount: Int
        let monthNumbers: [Int]
        let monthStartOffsets: [Int]
        let monthDayCounts: [Int]
        let monthWideNames: [String]
        let monthShortNames: [String]
        let monthNarrowNames: [String]
        let weekdayWideNames: [String]

        init?(year: Int, calendar: Calendar) {
            guard let jan1 = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
                  let nextJan1 = calendar.date(from: DateComponents(year: year + 1, month: 1, day: 1))
            else { return nil }

            let epoch = DayEpoch(calendar)
            let jan1DayNumber = epoch.dayNumber(year: year, month: 1, day: 1)
            let jan1Weekday = calendar.component(.weekday, from: jan1)
            let jan1WeekdayOffset = (jan1Weekday - calendar.firstWeekday + 7) % 7

            let daysInYear: Int
            let monthNumbers: [Int]
            let offsets: [Int]
            let counts: [Int]
            // Modern Gregorian years use fixed month tables to skip twenty-four ICU lookups
            if calendar.identifier == .gregorian, year >= 1600 {
                let isLeap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
                daysInYear = isLeap ? 366 : 365
                monthNumbers = Self.gregorianMonths
                offsets = isLeap ? Self.leapMonthOffsets : Self.commonMonthOffsets
                counts = isLeap ? Self.leapMonthCounts : Self.commonMonthCounts
            } else {
                guard let resolvedDays = calendar.dateComponents([.day], from: jan1, to: nextJan1).day,
                      resolvedDays > 0
                else { return nil }
                daysInYear = resolvedDays
                // Non-Gregorian calendars like Hebrew skip month six in common years while still numbering Elul thirteen
                let upperMonth = max(12, calendar.maximumRange(of: .month)?.upperBound.advanced(by: -1) ?? 12)
                var computedMonths: [Int] = []
                var computedOffsets: [Int] = []
                var computedCounts: [Int] = []
                computedMonths.reserveCapacity(upperMonth)
                computedOffsets.reserveCapacity(upperMonth)
                computedCounts.reserveCapacity(upperMonth)
                for month in 1...upperMonth {
                    guard let monthStart = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
                          calendar.component(.year, from: monthStart) == year,
                          calendar.component(.month, from: monthStart) == month
                    else { continue }
                    let offset: Int
                    if let jan1Day = jan1DayNumber, let monthDay = epoch.dayNumber(year: year, month: month, day: 1) {
                        offset = monthDay - jan1Day
                    } else {
                        offset = calendar.dateComponents([.day], from: jan1, to: monthStart).day ?? 0
                    }
                    computedMonths.append(month)
                    computedOffsets.append(min(max(offset, 0), max(0, daysInYear - 1)))
                    computedCounts.append(calendar.range(of: .day, in: .month, for: monthStart)?.count ?? 0)
                }
                monthNumbers = computedMonths
                offsets = computedOffsets
                counts = computedCounts
            }

            let firstIndex = min(max(calendar.firstWeekday - 1, 0), 6)
            let weekdays = calendar.standaloneWeekdaySymbols
            self.year = year
            self.jan1 = jan1
            self.nextJan1 = nextJan1
            self.daysInYear = daysInYear
            self.jan1DayNumber = jan1DayNumber
            self.jan1WeekdayOffset = jan1WeekdayOffset
            self.weekCount = (jan1WeekdayOffset + daysInYear + 6) / 7
            self.monthNumbers = monthNumbers
            self.monthStartOffsets = offsets
            self.monthDayCounts = counts
            self.monthWideNames = Self.monthSymbols(calendar.standaloneMonthSymbols, for: monthNumbers)
            self.monthShortNames = Self.monthSymbols(calendar.shortStandaloneMonthSymbols, for: monthNumbers)
            self.monthNarrowNames = Self.monthSymbols(calendar.veryShortStandaloneMonthSymbols, for: monthNumbers)
            self.weekdayWideNames = weekdays.count == 7
                ? (0..<7).map { weekdays[(firstIndex + $0) % 7] }
                : Array(repeating: "", count: 7)
        }

        func slotIndex(forMonth month: Int) -> Int? {
            if month >= 1, month <= monthNumbers.count, monthNumbers[month - 1] == month {
                return month - 1
            }
            return monthNumbers.firstIndex(of: month)
        }

        func resolveDay(_ doy: Int, calendar: Calendar) -> (month: Int, date: Date)? {
            for slot in monthStartOffsets.indices {
                let start = monthStartOffsets[slot]
                let count = monthDayCounts[slot]
                if doy >= start, doy < start + count {
                    let calendarMonth = monthNumbers[slot]
                    guard let date = calendar.date(from: DateComponents(year: year, month: calendarMonth, day: doy - start + 1)) else {
                        return nil
                    }
                    return (slot + 1, date)
                }
            }
            return nil
        }

        /// Elapsed days up to `now` when inspecting the current year so mid-year listeners aren't penalised
        func elapsedDays(now: Date, calendar: Calendar) -> Int {
            if now >= nextJan1 || now < jan1 { return daysInYear }
            let startOfToday = calendar.startOfDay(for: now)
            let elapsed = (calendar.dateComponents([.day], from: jan1, to: startOfToday).day ?? 0) + 1
            return min(max(elapsed, 1), daysInYear)
        }

        private static func monthSymbols(_ symbols: [String], for months: [Int]) -> [String] {
            let active = months.prefix(12)
            if active.count == 12, active.elementsEqual(1...12), symbols.count >= 12 {
                return Array(symbols.prefix(12))
            }
            var names: [String] = []
            names.reserveCapacity(12)
            for month in active {
                let index = month - 1
                names.append(symbols.indices.contains(index) ? symbols[index] : String(month))
            }
            while names.count < 12 {
                names.append(String(names.count + 1))
            }
            return names
        }
    }

    struct DayScan {
        let activeDays: Int
        let earliestActiveDay: Int?
        let biggestDay: Int?
        let biggestDaySeconds: Int
        let longestStreak: Int
        let longestStreakStartDay: Int?
    }

    static func scanDays(_ daySeconds: [Int]) -> DayScan {
        var activeDays = 0
        var earliestActiveDay: Int?
        var biggestDay: Int?
        var biggestDaySeconds = 0
        var longestStreak = 0
        var longestStreakStartDay: Int?
        var currentStreak = 0
        var currentStreakStart = 0

        for (doy, seconds) in daySeconds.enumerated() {
            if seconds > 0 {
                activeDays += 1
                if earliestActiveDay == nil { earliestActiveDay = doy }
                if seconds > biggestDaySeconds {
                    biggestDaySeconds = seconds
                    biggestDay = doy
                }
                currentStreak += 1
                if currentStreak == 1 { currentStreakStart = doy }
                if currentStreak > longestStreak {
                    longestStreak = currentStreak
                    longestStreakStartDay = currentStreakStart
                }
            } else {
                currentStreak = 0
            }
        }

        return DayScan(
            activeDays: activeDays,
            earliestActiveDay: earliestActiveDay,
            biggestDay: biggestDay,
            biggestDaySeconds: biggestDaySeconds,
            longestStreak: longestStreak,
            longestStreakStartDay: longestStreakStartDay
        )
    }

    static func buildConsistency(
        scan: DayScan,
        daySeconds: [Int],
        weekdaySeconds: [Int],
        grid: YearGrid,
        elapsedDays: Int
    ) -> ReplayYearStory.Consistency? {
        guard scan.activeDays > 0 else { return nil }

        var bestWeekdayIndex = 0
        var bestWeekdaySeconds = -1
        for (index, seconds) in weekdaySeconds.enumerated() where seconds > bestWeekdaySeconds {
            bestWeekdaySeconds = seconds
            bestWeekdayIndex = index
        }

        var weeklySeconds = Array(repeating: 0, count: grid.weekCount)
        var maxWeekSeconds = 0
        for (doy, seconds) in daySeconds.enumerated() where seconds > 0 {
            let week = (grid.jan1WeekdayOffset + doy) / 7
            guard week >= 0, week < weeklySeconds.count else { continue }
            weeklySeconds[week] += seconds
            if weeklySeconds[week] > maxWeekSeconds { maxWeekSeconds = weeklySeconds[week] }
        }
        let weeklyIntensity = weeklySeconds.map {
            maxWeekSeconds > 0 ? Double($0) / Double(maxWeekSeconds) : 0
        }

        let streakWeekRange: ClosedRange<Int>?
        let streakMonthRange: ClosedRange<Int>?
        if scan.longestStreak >= 2, let startDay = scan.longestStreakStartDay, grid.weekCount > 0 {
            let endDay = startDay + scan.longestStreak - 1
            let startWeek = min((grid.jan1WeekdayOffset + startDay) / 7, grid.weekCount - 1)
            let endWeek = min((grid.jan1WeekdayOffset + endDay) / 7, grid.weekCount - 1)
            streakWeekRange = startWeek...max(startWeek, endWeek)
            // Month slots follow the real start offsets, so short and leap months land right
            let startMonth = grid.monthStartOffsets.lastIndex { $0 <= startDay } ?? 0
            let endMonth = grid.monthStartOffsets.lastIndex { $0 <= endDay } ?? 0
            streakMonthRange = startMonth...max(startMonth, endMonth)
        } else {
            streakWeekRange = nil
            streakMonthRange = nil
        }

        return ReplayYearStory.Consistency(
            activeDays: scan.activeDays,
            // A clock or time zone change can log a play past today, so never show more active days than elapsed
            elapsedDays: max(elapsedDays, scan.activeDays),
            longestStreak: scan.longestStreak,
            bestWeekdayName: grid.weekdayWideNames[bestWeekdayIndex],
            weeklyIntensity: weeklyIntensity,
            streakWeekRange: streakWeekRange,
            streakMonthRange: streakMonthRange
        )
    }

    func buildBingeDay(
        scan: DayScan,
        grid: YearGrid,
        monthArcs: [ReplayYearStory.MonthArc],
        calendar: Calendar
    ) -> ReplayYearStory.BingeDay? {
        guard let doy = scan.biggestDay,
              scan.biggestDaySeconds > 0,
              let resolved = grid.resolveDay(doy, calendar: calendar)
        else { return nil }
        let minutes = Self.minutes(scan.biggestDaySeconds)
        let detail = dayDetail(doy, seconds: scan.biggestDaySeconds, month: resolved.month, grid: grid, monthArcs: monthArcs)

        if let record = detail.record {
            let track = bestTrack(in: record.songs)
            return ReplayYearStory.BingeDay(
                date: resolved.date,
                minutes: minutes,
                plays: record.total.plays,
                topTrack: track,
                trackScope: track != nil ? .thatDay : .none
            )
        }
        return ReplayYearStory.BingeDay(
            date: resolved.date,
            minutes: minutes,
            plays: nil,
            topTrack: detail.monthTop,
            trackScope: detail.monthTop != nil ? .thatMonth : .none
        )
    }

    /// Only vouches for the day's `daily` record when it matches `month.days` seconds cleanly, else that month's top song stands in
    private func dayDetail(
        _ doy: Int,
        seconds: Int,
        month: Int,
        grid: YearGrid,
        monthArcs: [ReplayYearStory.MonthArc]
    ) -> (record: Day?, monthTop: ReplayYearStory.RankedTrack?) {
        let record = grid.jan1DayNumber.flatMap { jan1Day in
            daily.first { $0.key == jan1Day + doy && $0.total.seconds == seconds }
        }
        let monthTop = monthArcs.indices.contains(month - 1) ? monthArcs[month - 1].topTrack : nil
        return (record, monthTop)
    }

    func buildOpeningTrack(
        earliestDoy: Int?,
        daySeconds: [Int],
        grid: YearGrid,
        monthArcs: [ReplayYearStory.MonthArc],
        calendar: Calendar
    ) -> ReplayYearStory.OpeningTrack? {
        if let doy = earliestDoy, let resolved = grid.resolveDay(doy, calendar: calendar) {
            let detail = dayDetail(doy, seconds: daySeconds[doy], month: resolved.month, grid: grid, monthArcs: monthArcs)
            if let record = detail.record, let top = bestTrack(in: record.songs) {
                let precision: ReplayYearStory.OpeningTrack.Precision =
                    record.songs.count == 1 ? .exactDaySingleTrack : .exactDayTopTrack
                return ReplayYearStory.OpeningTrack(
                    track: top.track,
                    date: resolved.date,
                    month: resolved.month,
                    thumbnail: top.thumbnail,
                    precision: precision
                )
            }
            if let monthTop = detail.monthTop {
                return ReplayYearStory.OpeningTrack(
                    track: monthTop.track,
                    date: resolved.date,
                    month: resolved.month,
                    thumbnail: monthTop.thumbnail,
                    precision: .firstActiveDayMonthTop
                )
            }
        }

        // No trustworthy first day or its month kept no songs, so use the earliest active month
        for arc in monthArcs where arc.minutes > 0 || arc.plays > 0 {
            guard let top = arc.topTrack else { continue }
            return ReplayYearStory.OpeningTrack(
                track: top.track,
                date: nil,
                month: arc.month,
                thumbnail: top.thumbnail,
                precision: .firstActiveMonthTop
            )
        }
        return nil
    }
}
