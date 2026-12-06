import Foundation

/// Steps reached over all the months kept
public struct ReplayMilestones: Sendable {
    public struct Song: Sendable {
        public let track: Track
        /// The step reached, not the plays themselves
        public let plays: Int
    }

    public struct Year: Sendable {
        public let year: Int
        public let artist: Card
    }

    /// The step reached, nil before the first
    public let hours: Int?
    /// Days in a row up to today, or yesterday before today's first play
    public let streak: Int
    public let longestStreak: Int
    /// Most played first
    public let songs: [Song]
    /// Each year's top artist, newest first
    public let topArtists: [Year]
}

extension ReplayStats {
    private static let playSteps = [10, 25, 50, 100, 250, 500, 1000, 2500, 5000]
    private static let hourSteps = [10, 24, 50, 100, 250, 500, 1000, 2500, 5000]

    /// Twenty four, midnight first, all zero for plays from before hours were kept
    public func minutesByHour(of period: ReplayPeriod) -> [Int] {
        var seconds = Array(repeating: 0, count: 24)
        for month in months where period.contains(month.key) {
            for (hour, heard) in month.hours.enumerated() where hour < 24 { seconds[hour] += heard }
        }
        return seconds.map(Self.minutes)
    }

    /// The first of the month first, as far as the last day kept
    public func minutesByDay(of month: ReplayMonth) -> [Int] {
        (months.first { $0.key == month }?.days.prefix(31) ?? []).map(Self.minutes)
    }

    /// `count` songs at most
    public func milestones(now: Date, calendar: Calendar, top count: Int) -> ReplayMilestones {
        // Days since a fixed midnight to midday, so a run crosses months and years and a clock change moves none
        let start = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
        func number(_ year: Int?, _ month: Int?, _ day: Int?) -> Int? {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)).flatMap { calendar.dateComponents([.day], from: start, to: $0).day }
        }
        let plays = playsByID()
        var seconds = 0
        var days = Set<Int>()
        for month in months {
            seconds += month.total.seconds
            // A month's days run on from its first, so the calendar is asked once
            guard let firstDay = number(month.key.year, month.key.month, 1) else { continue }
            for (index, heard) in month.days.enumerated() where heard > 0 { days.insert(firstDay + index) }
        }
        let parts = calendar.dateComponents([.year, .month, .day], from: now)
        let today = number(parts.year, parts.month, parts.day) ?? 0
        var back = days.contains(today) ? today : today - 1
        var streak = 0
        while days.contains(back) {
            streak += 1
            back -= 1
        }
        // Counted from each run's first day only
        let longest = days.lazy.filter { !days.contains($0 - 1) }.map { run in (run...).prefix { days.contains($0) }.count }.max() ?? 0
        let first = Self.playSteps[0]
        let played = plays.filter { $0.value >= first && tracks[$0.key] != nil }
            .sorted { $0.value != $1.value ? $0.value > $1.value : (tracks[$0.key]?.title ?? "") < (tracks[$1.key]?.title ?? "") }
            .prefix(count)
        return ReplayMilestones(
            hours: Self.step(seconds / 3600, of: Self.hourSteps),
            streak: streak,
            longestStreak: longest,
            songs: played.compactMap { id, total in
                guard let song = tracks[id], let step = Self.step(total, of: Self.playSteps) else { return nil }
                return ReplayMilestones.Song(track: song.track(id: id), plays: step)
            },
            topArtists: Set(months.map(\.key.year)).sorted(by: >).compactMap { year in
                summary(of: .year(year), top: 1).artists.first.map { ReplayMilestones.Year(year: year, artist: $0) }
            }
        )
    }

    private static func step(_ value: Int, of steps: [Int]) -> Int? {
        steps.last { $0 <= value }
    }
}
