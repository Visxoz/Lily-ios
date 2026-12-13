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
    /// Months in a row up to the newest kept with the same top artist, nil under two or once the newest is before last month
    public let artistRun: (name: String, months: Int)?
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
        let plays = playsByID()
        let epoch = Self.DayEpoch(calendar)
        var seconds = 0
        var days = Set<Int>()
        for month in months {
            seconds += month.total.seconds
            // A month's days run on from its first, so the calendar is asked once
            guard let firstDay = epoch.dayNumber(year: month.key.year, month: month.key.month, day: 1) else { continue }
            for (index, heard) in month.days.enumerated() where heard > 0 { days.insert(firstDay + index) }
        }
        let parts = calendar.dateComponents([.year, .month, .day], from: now)
        let today = epoch.dayNumber(year: parts.year, month: parts.month, day: parts.day) ?? 0
        var back = days.contains(today) ? today : today - 1
        var streak = 0
        while days.contains(back) {
            streak += 1
            back -= 1
        }
        // Counted from each run's first day only
        let longest = days.lazy.filter { !days.contains($0 - 1) }.map { run in (run...).prefix { days.contains($0) }.count }.max() ?? 0
        let first = Self.playSteps[0]
        let played: [(id: String, total: Int, song: Song)]
        if count > 0, count <= 64 {
            var best: [(id: String, total: Int, song: Song)] = []
            best.reserveCapacity(count)
            for (id, total) in plays where total >= first {
                guard let song = tracks[id] else { continue }
                if best.count == count {
                    let worst = best[count - 1]
                    if total < worst.total || (total == worst.total && !(song.title < worst.song.title)) { continue }
                    var at = count - 1
                    while at > 0 {
                        let prev = best[at - 1]
                        if !(total != prev.total ? total > prev.total : song.title < prev.song.title) { break }
                        best[at] = prev
                        at -= 1
                    }
                    best[at] = (id, total, song)
                } else {
                    best.append((id, total, song))
                    var at = best.count - 1
                    while at > 0 {
                        let prev = best[at - 1]
                        if !(total != prev.total ? total > prev.total : song.title < prev.song.title) { break }
                        best[at] = prev
                        at -= 1
                    }
                    best[at] = (id, total, song)
                }
            }
            played = best
        } else {
            played = plays.compactMap { id, total -> (id: String, total: Int, song: Song)? in
                guard total >= first, let song = tracks[id] else { return nil }
                return (id, total, song)
            }
            .sorted { $0.total != $1.total ? $0.total > $1.total : $0.song.title < $1.song.title }
            .prefix(max(0, count))
            .map { $0 }
        }
        return ReplayMilestones(
            hours: Self.step(seconds / 3600, of: Self.hourSteps),
            streak: streak,
            longestStreak: longest,
            songs: played.compactMap { id, total, song in
                guard let step = Self.step(total, of: Self.playSteps) else { return nil }
                return ReplayMilestones.Song(track: song.track(id: id), plays: step)
            },
            topArtists: Set(months.map(\.key.year)).sorted(by: >).compactMap { year in
                guard let top = topArtists(songs(of: .year(year)).songs, 1).first, let id = top.item.id else { return nil }
                return ReplayMilestones.Year(
                    year: year,
                    artist: Card(kind: .artist, id: id, title: top.item.name, subtitle: Formatting.plays(top.tally.plays))
                )
            },
            artistRun: topArtistRun(now: now, calendar: calendar)
        )
    }

    private static func step(_ value: Int, of steps: [Int]) -> Int? {
        steps.last { $0 <= value }
    }
}
