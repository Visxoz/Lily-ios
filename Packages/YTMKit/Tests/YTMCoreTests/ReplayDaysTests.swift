import Foundation
import Testing
@testable import YTMCore

struct ReplayDaysTests {
    private let calendar = gmtCalendar

    private func moment(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)) ?? .distantPast
    }

    private func song(_ id: String, by artists: [ArtistRef] = []) -> Track {
        Track(id: id, title: "Song \(id)", artists: artists)
    }

    private func play(_ track: Track, _ stats: inout ReplayStats, times: Int = 1, seconds: Double = 60, at date: Date) {
        for _ in 0..<times { stats.add(.init(track, plays: 1, seconds: seconds, at: date, calendar: calendar)) }
    }

    private func days(_ from: Date, _ through: Date) throws -> ReplayPeriod {
        try .days(#require(ReplayDays(from: from, through: through, calendar: calendar)))
    }

    @Test func rangesSumAcrossAMonthsEnd() throws {
        var stats = ReplayStats()
        play(song("a"), &stats, seconds: 120, at: moment(2026, 10, 31, 23))
        play(song("b"), &stats, times: 2, at: moment(2026, 11, 1, 0))
        play(song("c"), &stats, at: moment(2026, 11, 3))
        let edge = try days(moment(2026, 11, 1), moment(2026, 10, 31))
        let summary = stats.summary(of: edge, top: 5)
        #expect(!summary.partial)
        #expect(summary.plays == 3, "either way round")
        #expect(summary.minutes == 4)
        #expect(summary.songs.map(\.id) == ["b", "a"])
        let quiet = try days(moment(2026, 11, 2), moment(2026, 11, 2))
        #expect(stats.summary(of: quiet, top: 5).plays == 0, "a day with nothing played")
    }

    @Test func aFileFromBeforeDaysOfSongsShowsTimeOnly() throws {
        let json = #"{"months": [{"key": {"year": 2026, "month": 11}, "songs": {"a": {"plays": 1, "seconds": 600}}, "days": [600]}], "tracks": {"a": {"title": "Song a"}}}"#
        var stats = try JSONDecoder().decode(ReplayStats.self, from: Data(json.utf8))
        let first = try days(moment(2026, 11, 1), moment(2026, 11, 1))
        let second = try days(moment(2026, 11, 2), moment(2026, 11, 2))
        let both = try days(moment(2026, 11, 1), moment(2026, 11, 2))
        let old = stats.summary(of: first, top: 5)
        #expect(old.partial && old.minutes == 10 && old.songs.isEmpty, "time from the month's days, no songs it can't vouch for")
        play(song("b"), &stats, at: moment(2026, 11, 2))
        #expect(stats.summary(of: second, top: 5).songs.map(\.id) == ["b"])
        #expect(stats.summary(of: both, top: 5).partial, "reaching back past the detail")
        let saved = try JSONDecoder().decode(ReplayStats.self, from: JSONEncoder().encode(stats))
        #expect(saved.summary(of: second, top: 5).plays == 1, "saved and read back")
    }

    @Test func daysPastTheLimitArePruned() throws {
        var stats = ReplayStats()
        let start = moment(2026, 1, 1)
        play(song("old"), &stats, at: start)
        play(song("a"), &stats, at: try #require(calendar.date(byAdding: .day, value: ReplayStats.dayLimit - 1, to: start)))
        #expect(stats.daily.count == 2)
        play(song("a"), &stats, at: try #require(calendar.date(byAdding: .day, value: ReplayStats.dayLimit, to: start)))
        #expect(stats.daily.count == 2, "the first day goes")
        let first = try days(start, start)
        let pruned = stats.summary(of: first, top: 5)
        #expect(pruned.partial && pruned.minutes == 1)
        let before = stats.summary(of: try days(moment(2025, 12, 20), start), top: 5)
        #expect(before.partial && before.minutes == 1, "months wholly before the detail still show their time")
        #expect(stats.tracks["old"] != nil, "still held by its month")
    }

    @Test func rangesReachBackToTheOldestMonthKept() {
        #expect(ReplayStats.oldestKept(now: moment(2026, 12, 11), calendar: calendar) == moment(2024, 1, 1, 0))
    }

    @Test func earlyPlaysKeepTheirDays() throws {
        var saved = ReplayStats()
        play(song("a"), &saved, at: moment(2026, 11, 2))
        var early = ReplayStats()
        play(song("b"), &early, times: 2, at: moment(2026, 11, 2))
        saved.merge(early)
        let day = try days(moment(2026, 11, 2), moment(2026, 11, 2))
        let summary = saved.summary(of: day, top: 5)
        #expect(!summary.partial)
        #expect(summary.songs.map(\.id) == ["b", "a"])
    }

    @Test func anArtistsOwnNumbers() {
        var stats = ReplayStats()
        let x = ArtistRef(id: "UCx", name: "X")
        let y = ArtistRef(id: "UCy", name: "Y")
        play(song("a", by: [x]), &stats, times: 3, at: moment(2026, 11, 2))
        play(song("b", by: [ArtistRef(id: nil, name: "x")]), &stats, at: moment(2026, 10, 2))
        play(song("c", by: [y]), &stats, times: 5, at: moment(2026, 11, 2))
        let mine = stats.artist(id: "UCx", name: "Someone else", top: 5)
        #expect(mine?.plays == 4, "by ID, then their songs by name")
        #expect(mine?.minutes == 4)
        #expect(mine?.rank == 2)
        #expect(mine?.songs.map(\.id) == ["a", "b"])
        #expect(stats.artist(id: "UCz", name: "Y", top: 5)?.rank == 1, "by name when the ID was never seen")
        #expect(stats.artist(id: "UCz", name: "Z", top: 5) == nil)
    }

    @Test(arguments: [Calendar.Identifier.gregorian, .buddhist])
    func aDayHasOneNumberInEveryZone(_ identifier: Calendar.Identifier) throws {
        let first = identifier == .buddhist ? 2544 : 2001
        for zone in ["America/New_York", "GMT", "Asia/Tokyo"] {
            var local = Calendar(identifier: identifier)
            local.timeZone = try #require(TimeZone(identifier: zone))
            #expect(ReplayStats.dayNumber(year: first, month: 1, day: 1, calendar: local) == 0, "\(zone)")
            #expect(ReplayStats.dayNumber(year: first + 1, month: 7, day: 1, calendar: local) == 546, "\(zone)")
        }
    }

    @Test func daysNumberedOneTooHighAreRepairedOnce() throws {
        let first = try #require(ReplayStats.dayNumber(year: 2026, month: 11, day: 1, calendar: calendar))
        let json = """
        {"months": [{"key": {"year": 2026, "month": 11}, "songs": {"a": {"plays": 3, "seconds": 1020}}, "days": [600, 120, 300]}],
         "tracks": {"a": {"title": "Song a"}},
         "daily": [{"key": \(first + 3), "songs": {"a": {"plays": 1, "seconds": 300}}, "total": {"plays": 1, "seconds": 300}},
                   {"key": \(first + 2), "songs": {"a": {"plays": 1, "seconds": 120}}, "total": {"plays": 1, "seconds": 120}},
                   {"key": \(first + 1), "songs": {"a": {"plays": 1, "seconds": 600}}, "total": {"plays": 1, "seconds": 600}}]}
        """
        var stats = try JSONDecoder().decode(ReplayStats.self, from: Data(json.utf8))
        let range = try days(moment(2026, 11, 1), moment(2026, 11, 3))
        #expect(stats.summary(of: range, top: 5).partial)
        let repaired = stats.repairDayKeys(calendar: calendar)
        #expect(repaired)
        let summary = stats.summary(of: range, top: 5)
        #expect(!summary.partial && summary.plays == 3)
        let again = stats.repairDayKeys(calendar: calendar)
        #expect(!again && stats.daily.map(\.key) == [first + 2, first + 1, first])
    }

    @Test func dayNumberMatchesCalendarAcrossLeapYearsPre2001DSTAndNonGregorian() {
        func reference(_ year: Int, _ month: Int, _ day: Int, calendar: Calendar) -> Int? {
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = calendar.timeZone
            guard let start = gregorian.date(from: DateComponents(year: 2001, month: 1, day: 1)) else { return nil }
            return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))
                .flatMap { calendar.dateComponents([.day], from: start, to: $0).day }
        }
        var ny = Calendar(identifier: .gregorian)
        ny.timeZone = TimeZone(identifier: "America/New_York") ?? .gmt
        let japanese = Calendar(identifier: .japanese)
        let samples = [
            (2024, 2, 29), (2024, 3, 1), (2024, 3, 10), (2024, 11, 3),
            (2001, 1, 1), (2000, 12, 31), (2000, 12, 30), (2000, 2, 29),
            (1999, 12, 31), (1970, 1, 1), (1969, 12, 31), (1900, 2, 28),
        ]
        for cal in [calendar, ny] {
            for (y, m, d) in samples {
                #expect(ReplayStats.dayNumber(year: y, month: m, day: d, calendar: cal) == reference(y, m, d, calendar: cal), "\(y)-\(m)-\(d)")
            }
        }
        // Invalid calendar dates still match Calendar's own resolution without crashing
        for (y, m, d) in [(2023, 2, 29), (2024, 4, 31), (2024, 0, 1), (2024, 13, 1)] {
            #expect(ReplayStats.dayNumber(year: y, month: m, day: d, calendar: calendar) == reference(y, m, d, calendar: calendar))
        }
        #expect(ReplayStats.dayNumber(year: 6, month: 6, day: 15, calendar: japanese) == reference(6, 6, 15, calendar: japanese))
    }
}
