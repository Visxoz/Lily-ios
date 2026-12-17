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
        days.reserveCapacity(months.reduce(0) { $0 + $1.days.count })
        var yearArtists: [Int: [String: ArtistEntry]] = [:]
        for month in months {
            seconds += month.total.seconds
            for (id, tally) in month.songs {
                guard let song = tracks[id] else { continue }
                Self.addArtists(of: song, songId: id, tally: tally, to: &yearArtists[month.key.year, default: [:]])
            }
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
        let eligible = plays.lazy.compactMap { id, total -> Ranked<SongEntry>? in
            guard total >= first, let song = tracks[id] else { return nil }
            return Ranked(item: SongEntry(id: id, song: song), tally: Tally(plays: total, seconds: 0))
        }
        let played = Self.top(eligible, count, by: Self.songComesBefore)
        let topArtists: [ReplayMilestones.Year] = yearArtists.keys.sorted(by: >).compactMap { year in
            guard let artists = yearArtists[year],
                  let top = Self.top(
                      artists.values.lazy.compactMap { $0.artist.id != nil ? Ranked(item: $0.artist, tally: $0.tally) : nil },
                      1,
                      name: \.name
                  ).first,
                  let id = top.item.id
            else { return nil }
            return ReplayMilestones.Year(
                year: year,
                artist: Card(
                    kind: .artist, id: id, title: top.item.name,
                    subtitle: Formatting.plays(top.tally.plays),
                    thumbnail: artistThumbnails[id]
                )
            )
        }
        return ReplayMilestones(
            hours: Self.step(seconds / 3600, of: Self.hourSteps),
            streak: streak,
            longestStreak: longest,
            songs: played.compactMap { ranked in
                guard let step = Self.step(ranked.tally.plays, of: Self.playSteps) else { return nil }
                return ReplayMilestones.Song(track: ranked.item.song.track(id: ranked.item.id), plays: step)
            },
            topArtists: topArtists,
            artistRun: topArtistRun(now: now, calendar: calendar)
        )
    }

    private static func step(_ value: Int, of steps: [Int]) -> Int? {
        steps.last { $0 <= value }
    }
}
