import Foundation
import Testing
@testable import YTMCore

extension ReplayYearStoryTests {
    @Test func leapYearIndexesFeb29AndWeekCountAccurately() throws {
        var stats = ReplayStats()
        let song = track("leap", title: "Leap")
        play(song, in: &stats, times: 2, seconds: 300, at: moment(2024, 2, 29, 10))
        play(song, in: &stats, times: 1, seconds: 120, at: moment(2024, 3, 1, 10))
        play(song, in: &stats, times: 1, seconds: 120, at: moment(2024, 12, 31, 10))

        var sundayFirst = calendar
        sundayFirst.firstWeekday = 1
        let grid2024 = try #require(ReplayStats.YearGrid(year: 2024, calendar: sundayFirst))
        #expect(grid2024.jan1WeekdayOffset == 1)
        #expect(grid2024.weekCount == 53)
        let story = try #require(stats.yearStory(for: 2024, now: moment(2025, 1, 1), calendar: sundayFirst))
        let consistency = try #require(story.consistency)
        #expect(consistency.elapsedDays == 366)
        #expect(consistency.weeklyIntensity.count == 53)
        #expect(consistency.weeklyIntensity[8] == 1.0)
        #expect(consistency.streakWeekRange == 8...8)
        #expect(consistency.longestStreak == 2, "Feb 29 to Mar 1 is a 2-day streak")

        // 2028 starts on Saturday so offset is 6 when Sunday is first, spanning 54 weeks
        let grid2028 = try #require(ReplayStats.YearGrid(year: 2028, calendar: sundayFirst))
        #expect(grid2028.jan1WeekdayOffset == 6)
        #expect(grid2028.weekCount == 54)
        var stats2028 = ReplayStats()
        play(song, in: &stats2028, times: 2, seconds: 180, at: moment(2028, 2, 29, 12), calendar: sundayFirst)
        let story2028 = try #require(stats2028.yearStory(for: 2028, now: moment(2028, 12, 31), calendar: sundayFirst))
        let consistency2028 = try #require(story2028.consistency)
        #expect(consistency2028.elapsedDays == 366)
        #expect(consistency2028.weeklyIntensity.count == 54)
        #expect(consistency2028.weeklyIntensity[9] == 1.0)
        #expect(consistency2028.streakWeekRange == nil)
    }

    @Test func yearGridMatchesAcrossCalendars() throws {
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = .gmt
        iso.locale = Locale(identifier: "en_GB")
        iso.firstWeekday = 2

        var gregorian = calendar
        gregorian.locale = Locale(identifier: "en_GB")
        gregorian.firstWeekday = 2

        // Gregorian day numbers skip the calendar and ISO ones don't, over common, leap, century and four-hundred-year leap years
        for year in [2000, 2024, 2026, 2028, 2100] {
            let civil = try #require(ReplayStats.YearGrid(year: year, calendar: gregorian))
            let general = try #require(ReplayStats.YearGrid(year: year, calendar: iso))
            #expect(civil.daysInYear == general.daysInYear)
            #expect(civil.jan1WeekdayOffset == general.jan1WeekdayOffset)
            #expect(civil.weekCount == general.weekCount)
            #expect(civil.monthStartOffsets == general.monthStartOffsets)
            #expect(civil.monthDayCounts == general.monthDayCounts)
            #expect(civil.monthShortNames == general.monthShortNames)
        }

        // Non-Gregorian calendars preserve their own short month symbols
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = .gmt
        var stats = ReplayStats()
        let song = track("buddhist", title: "Lotus", artists: [ArtistRef(id: "UCb", name: "River")])
        let date = try #require(buddhist.date(from: DateComponents(year: 2569, month: 4, day: 15, hour: 10)))
        let now = try #require(buddhist.date(from: DateComponents(year: 2569, month: 12, day: 31, hour: 10)))
        play(song, in: &stats, times: 2, seconds: 180, at: date, calendar: buddhist)
        let story = try #require(stats.yearStory(for: 2569, now: now, calendar: buddhist))
        #expect(story.year == 2569)
        #expect(story.monthShortNames == Array(buddhist.shortStandaloneMonthSymbols.prefix(12)))
        #expect(story.consistency?.elapsedDays == 365)
        #expect(story.consistency?.weeklyIntensity.count == 53)

        var persian = Calendar(identifier: .persian)
        persian.timeZone = .gmt
        persian.locale = Locale(identifier: "en_GB")
        var persianStats = ReplayStats()
        let persianDate = try #require(persian.date(from: DateComponents(year: 1404, month: 1, day: 15, hour: 10)))
        let persianNow = try #require(persian.date(from: DateComponents(year: 1404, month: 12, day: 20, hour: 10)))
        play(song, in: &persianStats, times: 2, seconds: 180, at: persianDate, calendar: persian)
        let persianStory = try #require(persianStats.yearStory(for: 1404, now: persianNow, calendar: persian))
        #expect(persianStory.monthShortNames == Array(persian.shortStandaloneMonthSymbols.prefix(12)))
    }

    @Test func weeklyIntensityAndCrossWeekStreakRangeMatchCalendarWeeks() throws {
        var sundayFirst = calendar
        sundayFirst.firstWeekday = 1
        var stats = ReplayStats()
        let song = track("w", title: "Cadence")

        // Jan 1 2026 is Thursday so offset is 4, putting Jan 2 and 3 in week 0 and Jan 4 and 5 in week 1
        play(song, in: &stats, times: 1, seconds: 300, at: moment(2026, 1, 2, 12), calendar: sundayFirst)
        play(song, in: &stats, times: 1, seconds: 300, at: moment(2026, 1, 3, 12), calendar: sundayFirst)
        play(song, in: &stats, times: 1, seconds: 600, at: moment(2026, 1, 4, 12), calendar: sundayFirst)
        play(song, in: &stats, times: 1, seconds: 600, at: moment(2026, 1, 5, 12), calendar: sundayFirst)
        // Isolated quieter play in March
        play(song, in: &stats, times: 1, seconds: 300, at: moment(2026, 3, 10, 12), calendar: sundayFirst)

        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: sundayFirst))
        let consistency = try #require(story.consistency)
        #expect(consistency.longestStreak == 4)
        #expect(consistency.streakWeekRange == 0...1)
        #expect(consistency.weeklyIntensity.count == 53)
        #expect(consistency.weeklyIntensity[0] == 0.5)
        #expect(consistency.weeklyIntensity[1] == 1.0)
        #expect(consistency.weeklyIntensity[2] == 0.0)
    }

    @Test func activeDaysCountAgainstTheDaysSoFarInAYearInProgress() throws {
        var stats = ReplayStats()
        let song = track("d", title: "Daily")
        // Every day up to 14 December reads 348 of 348, not 348 of 365
        for offset in 0..<348 {
            let date = try #require(calendar.date(byAdding: .day, value: offset, to: moment(2026, 1, 1)))
            play(song, in: &stats, at: date)
        }
        let consistency = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 14, 18), calendar: calendar)?.consistency)
        #expect(consistency.activeDays == 348)
        #expect(consistency.elapsedDays == 348)

        // A play logged past today after a time zone change never shows more active days than elapsed
        play(song, in: &stats, at: moment(2026, 12, 15))
        let ahead = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 14, 18), calendar: calendar)?.consistency)
        #expect(ahead.activeDays == 349)
        #expect(ahead.elapsedDays == 349)
    }

    @Test func bestWeekdayNameYearGridElapsedDaysAndDSTBoundaries() throws {
        var sundayFirst = calendar
        sundayFirst.locale = Locale(identifier: "en_GB")
        sundayFirst.firstWeekday = 1

        var mondayFirst = sundayFirst
        mondayFirst.firstWeekday = 2

        // 2026-01-04 is Sunday and 2026-01-05 is Monday
        var stats = ReplayStats()
        let song = track("wk")
        play(song, in: &stats, times: 2, seconds: 300, at: moment(2026, 1, 4, 12), calendar: sundayFirst)
        play(song, in: &stats, times: 1, seconds: 120, at: moment(2026, 1, 5, 12), calendar: sundayFirst)
        #expect(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: sundayFirst)?.consistency?.bestWeekdayName == "Sunday")
        #expect(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: mondayFirst)?.consistency?.bestWeekdayName == "Sunday")

        play(song, in: &stats, times: 3, seconds: 300, at: moment(2026, 1, 5, 12), calendar: sundayFirst)
        #expect(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: sundayFirst)?.consistency?.bestWeekdayName == "Monday")
        #expect(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: mondayFirst)?.consistency?.bestWeekdayName == "Monday")

        // Elapsed days across common, leap, past and future years
        let grid2026 = try #require(ReplayStats.YearGrid(year: 2026, calendar: sundayFirst))
        #expect(grid2026.elapsedDays(now: moment(2026, 1, 1, 6), calendar: sundayFirst) == 1)
        #expect(grid2026.elapsedDays(now: moment(2026, 3, 1, 12), calendar: sundayFirst) == 60)
        #expect(grid2026.elapsedDays(now: moment(2026, 12, 31, 23), calendar: sundayFirst) == 365)
        #expect(grid2026.elapsedDays(now: moment(2027, 6, 1, 12), calendar: sundayFirst) == 365)
        #expect(grid2026.elapsedDays(now: moment(2025, 6, 1, 12), calendar: sundayFirst) == 365)

        let grid2024 = try #require(ReplayStats.YearGrid(year: 2024, calendar: sundayFirst))
        #expect(grid2024.elapsedDays(now: moment(2024, 3, 1, 12), calendar: sundayFirst) == 61)
        #expect(grid2024.elapsedDays(now: moment(2024, 12, 31, 23), calendar: sundayFirst) == 366)

        // DST spring-forward and fall-back dates in America/New_York
        var ny = Calendar(identifier: .gregorian)
        ny.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        ny.locale = Locale(identifier: "en_US")
        let gridNY = try #require(ReplayStats.YearGrid(year: 2026, calendar: ny))
        let springForward = try #require(ny.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12)))
        let afterSpring = try #require(ny.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 12)))
        let fallBack = try #require(ny.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12)))
        let afterFall = try #require(ny.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 12)))
        #expect(gridNY.elapsedDays(now: springForward, calendar: ny) == 67)
        #expect(gridNY.elapsedDays(now: afterSpring, calendar: ny) == 68)
        #expect(gridNY.elapsedDays(now: fallBack, calendar: ny) == 305)
        #expect(gridNY.elapsedDays(now: afterFall, calendar: ny) == 306)
        let resolvedSpring = try #require(gridNY.resolveDay(66, calendar: ny))
        #expect(resolvedSpring.month == 3 && ny.component(.day, from: resolvedSpring.date) == 8)
        let resolvedFall = try #require(gridNY.resolveDay(304, calendar: ny))
        #expect(resolvedFall.month == 11 && ny.component(.day, from: resolvedFall.date) == 1)
    }

    @Test func consistencyBoundaryWeeksTieBreaksAndNonConsecutiveDays() throws {
        var sundayFirst = calendar
        sundayFirst.firstWeekday = 1
        var mondayFirst = calendar
        mondayFirst.firstWeekday = 2
        let song = track("bd")

        // Dec 29 to 31 in 54-week leap year 2028 touches the final 54th week slot at index 53
        var stats2028 = ReplayStats()
        for day in 29...31 {
            play(song, in: &stats2028, times: 1, seconds: 180, at: moment(2028, 12, day, 12), calendar: sundayFirst)
        }
        let c2028 = try #require(stats2028.yearStory(for: 2028, now: moment(2028, 12, 31), calendar: sundayFirst)?.consistency)
        #expect(c2028.weeklyIntensity.count == 54)
        #expect(c2028.weeklyIntensity[53] > 0)
        #expect(c2028.streakWeekRange == 52...53)

        // Sat Jan 3 to Sun Jan 4 2026 sits in one week under Monday-first but crosses weeks under Sunday-first
        var weekend = ReplayStats()
        play(song, in: &weekend, times: 1, seconds: 180, at: moment(2026, 1, 3, 12), calendar: sundayFirst)
        play(song, in: &weekend, times: 1, seconds: 180, at: moment(2026, 1, 4, 12), calendar: sundayFirst)
        #expect(weekend.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: mondayFirst)?.consistency?.streakWeekRange == 0...0)
        #expect(weekend.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: sundayFirst)?.consistency?.streakWeekRange == 0...1)

        // Equal-length streaks break in favour of the earliest streak
        var tieStats = ReplayStats()
        for day in 2...4 {
            play(song, in: &tieStats, times: 1, seconds: 180, at: moment(2026, 1, day, 12), calendar: mondayFirst)
        }
        for day in 10...12 {
            play(song, in: &tieStats, times: 2, seconds: 180, at: moment(2026, 6, day, 12), calendar: mondayFirst)
        }
        let tieConsistency = try #require(tieStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: mondayFirst)?.consistency)
        #expect(tieConsistency.longestStreak == 3)
        #expect(tieConsistency.streakWeekRange == 0...0)

        // Two non-consecutive active days keep the consistency slide without a streak range
        var spaced = ReplayStats()
        play(song, in: &spaced, times: 1, seconds: 180, at: moment(2026, 5, 1, 12), calendar: mondayFirst)
        play(song, in: &spaced, times: 1, seconds: 180, at: moment(2026, 5, 5, 12), calendar: mondayFirst)
        let spacedStory = try #require(spaced.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: mondayFirst))
        #expect(spacedStory.consistency?.activeDays == 2)
        #expect(spacedStory.consistency?.longestStreak == 1)
        #expect(spacedStory.consistency?.streakWeekRange == nil)
        #expect(spacedStory.availableSlides.contains(.consistency))
    }

    @Test func streakMonthRangeFollowsRealCalendarMonths() throws {
        let song = track("months")

        // 27-28 Feb sits wholly in February, though an even split of the year would light March too
        var february = ReplayStats()
        for day in 27...28 {
            play(song, in: &february, times: 1, seconds: 180, at: moment(2026, 2, day, 12))
        }
        #expect(february.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.consistency?.streakMonthRange == 1...1)

        var crossing = ReplayStats()
        for date in [moment(2026, 1, 30), moment(2026, 1, 31), moment(2026, 2, 1), moment(2026, 2, 2)] {
            play(song, in: &crossing, at: date)
        }
        #expect(crossing.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.consistency?.streakMonthRange == 0...1)

        var single = ReplayStats()
        play(song, in: &single, times: 1, seconds: 180, at: moment(2026, 5, 1, 12))
        let singleConsistency = try #require(single.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.consistency)
        #expect(singleConsistency.streakMonthRange == nil)
    }

    @Test func hebrewLeapYearHandlesThirteenthMonthDaysAndBingeDaySafely() throws {
        var hebrew = Calendar(identifier: .hebrew)
        hebrew.timeZone = .gmt
        let grid = try #require(ReplayStats.YearGrid(year: 5784, calendar: hebrew))
        #expect(grid.monthStartOffsets.count == 13)
        #expect(grid.daysInYear > 380)

        var stats = ReplayStats()
        let first = track("h1", title: "Tishri Song")
        let thirteenth = track("h13", title: "Elul Song")
        let d1 = try #require(hebrew.date(from: DateComponents(year: 5784, month: 1, day: 10, hour: 12)))
        let d13 = try #require(hebrew.date(from: DateComponents(year: 5784, month: 13, day: 15, hour: 12)))
        let end = try #require(hebrew.date(from: DateComponents(year: 5784, month: 13, day: 29, hour: 12)))
        play(first, in: &stats, times: 2, seconds: 180, at: d1, calendar: hebrew)
        play(thirteenth, in: &stats, times: 5, seconds: 300, at: d13, calendar: hebrew)

        let story = try #require(stats.yearStory(for: 5784, now: end, calendar: hebrew))
        #expect(story.totalPlays == 7)
        #expect(story.totalMinutes == 31)
        #expect(story.months.count == 12)
        #expect(story.monthNarrowNames.count == 12)
        #expect(story.consistency?.activeDays == 2)
        #expect(story.biggestDay?.topTrack?.id == "h13")
        #expect(story.biggestDay?.trackScope == .thatDay)

        // Pruning daily past month 13 still resolves the binge day safely with zero out-of-bounds crash
        let later = try #require(hebrew.date(from: DateComponents(year: 5785, month: 6, day: 15, hour: 12)))
        play(first, in: &stats, times: 1, seconds: 120, at: later, calendar: hebrew)
        let prunedStory = try #require(stats.yearStory(for: 5784, now: later, calendar: hebrew))
        let prunedBinge = try #require(prunedStory.biggestDay)
        #expect(prunedBinge.trackScope == .none)
        #expect(prunedBinge.plays == nil)
    }

    @Test func hebrewCommonYearKeepsElulInTheArcAndActiveDays() throws {
        var hebrew = Calendar(identifier: .hebrew)
        hebrew.timeZone = .gmt
        // 5785 is a common year, yet Foundation still numbers Elul as month thirteen
        let grid = try #require(ReplayStats.YearGrid(year: 5785, calendar: hebrew))
        #expect(grid.daysInYear < 360)
        let tishri = try #require(hebrew.date(from: DateComponents(year: 5785, month: 1, day: 10, hour: 12)))
        let elul = try #require(hebrew.date(from: DateComponents(year: 5785, month: 13, day: 15, hour: 12)))
        let end = try #require(hebrew.date(from: DateComponents(year: 5785, month: 13, day: 29, hour: 12)))
        try #require(hebrew.component(.year, from: elul) == 5785 && hebrew.component(.month, from: elul) == 13)

        var stats = ReplayStats()
        play(track("t", title: "Tishri Song"), in: &stats, times: 2, seconds: 180, at: tishri, calendar: hebrew)
        play(track("e", title: "Elul Song"), in: &stats, times: 5, seconds: 300, at: elul, calendar: hebrew)

        let story = try #require(stats.yearStory(for: 5785, now: end, calendar: hebrew))
        #expect(story.totalPlays == 7)
        #expect(story.months.reduce(0) { $0 + $1.plays } == 7, "Elul's plays belong in the monthly arc")
        #expect(story.months.contains { $0.topTrack?.id == "e" })
        #expect(story.consistency?.activeDays == 2)
        #expect(story.biggestDay?.topTrack?.id == "e")
    }
}
