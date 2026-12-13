import SwiftUI
import YTMCore

/// Worked out off the main actor with the summary
nonisolated struct ReplayExtras: Sendable {
    /// Twenty four, nil for plays from before hours were kept
    let clock: [Int]?
    /// A month period's days, nil for others or with none kept
    let days: (month: ReplayMonth, minutes: [Int])?
    /// Seven, the phone's first weekday first, nil under two heard, as one bar only repeats the summary
    let weekdays: [Int]?
    /// Against as many days just before
    let change: (change: Double, days: Int)?

    init(_ stats: ReplayStats, period: ReplayPeriod) {
        let calendar = Calendar.autoupdatingCurrent
        let clock = stats.minutesByHour(of: period)
        self.clock = clock.contains { $0 > 0 } ? clock : nil
        let weekdays = stats.minutesByWeekday(of: period, calendar: calendar)
        self.weekdays = weekdays.count(where: { $0 > 0 }) > 1 ? weekdays : nil
        change = stats.change(of: period, now: .now, calendar: calendar)
        if case .month(let month) = period {
            let minutes = stats.minutesByDay(of: month)
            days = minutes.contains { $0 > 0 } ? (month, minutes) : nil
        } else {
            days = nil
        }
    }
}

/// Each part left out with nothing to show
struct ReplayExtrasView: View {
    let extras: ReplayExtras?
    /// Apart, as they cover every month kept whatever the period
    let milestones: ReplayMilestones?

    var body: some View {
        if let days = extras?.days {
            SectionHeader(title: String(localized: "Calendar"), more: nil)
            ReplayCalendar(month: days.month, minutes: days.minutes)
        }
        if let clock = extras?.clock {
            SectionHeader(title: String(localized: "Listening clock"), more: nil)
            ReplayClock(minutes: clock)
        }
        if let weekdays = extras?.weekdays {
            SectionHeader(title: String(localized: "Days of the week"), more: nil)
            ReplayWeek(minutes: weekdays)
        }
        let tiles: [MilestoneTiles.Tile] = (milestones.map(Self.tiles) ?? []) + (extras.map(Self.periodTiles) ?? [])
        if !tiles.isEmpty {
            SectionHeader(title: String(localized: "Milestones"), more: nil)
            MilestoneTiles(tiles: tiles)
        }
    }

    private static func periodTiles(_ extras: ReplayExtras) -> [MilestoneTiles.Tile] {
        var tiles: [MilestoneTiles.Tile] = []
        if let change = extras.change {
            let value = change.change.formatted(.percent.precision(.fractionLength(0)).sign(strategy: .always()))
            tiles.append(.init(value: value, label: String(localized: "Against the \(change.days) days before")))
        }
        return tiles
    }

    private static func tiles(_ milestones: ReplayMilestones) -> [MilestoneTiles.Tile] {
        var tiles: [MilestoneTiles.Tile] = []
        if let hours = milestones.hours {
            tiles.append(.init(value: String(localized: "\(hours) hours"), label: String(localized: "Listened")))
        }
        if milestones.streak > 1 {
            tiles.append(.init(value: String(localized: "\(milestones.streak) days"), label: String(localized: "In a row so far")))
        }
        if milestones.longestStreak > max(milestones.streak, 1) {
            tiles.append(.init(value: String(localized: "\(milestones.longestStreak) days"), label: String(localized: "Your longest run")))
        }
        for song in milestones.songs {
            tiles.append(.init(value: Formatting.plays(song.plays), label: song.track.title))
        }
        if let run = milestones.artistRun {
            tiles.append(.init(value: run.name, label: String(localized: "Top artist \(run.months) months running")))
        }
        for top in milestones.topArtists {
            tiles.append(.init(value: top.artist.title, label: String(localized: "Top artist of \(String(top.year))")))
        }
        return tiles
    }
}

/// Bars to scale, `best` in the accent, a label under each
struct ReplayBars: View {
    let minutes: [Int]
    let best: Int
    let height: CGFloat
    let spacing: CGFloat
    /// A space for none, so every bar sits on one line
    let label: (Int) -> String

    @Environment(\.theme) private var theme

    var body: some View {
        let peak = CGFloat(max(minutes.max() ?? 0, 1))
        HStack(alignment: .bottom, spacing: spacing) {
            ForEach(minutes.indices, id: \.self) { index in
                VStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(index == best ? theme.accent : theme.ink.opacity(0.3))
                        .frame(height: max(4, height * CGFloat(minutes[index]) / peak))
                    Text(label(index))
                        .scaledFont(11, weight: .semibold)
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize()
                }
                // Every column an equal share, a wider label overflows centred
                .frame(minWidth: 0, maxWidth: .infinity)
            }
        }
    }
}

/// The most listened and its minutes, as the summary line reads
private struct PeakLine: View {
    let title: String
    let minutes: Int

    @Environment(\.theme) private var theme

    var body: some View {
        Text(joining: [
            Text(title).fontWeight(.bold),
            Text(verbatim: "  •  "),
            Text("\(minutes) minutes listened").foregroundStyle(theme.textSecondary),
        ])
        .scaledFont(14)
        .foregroundStyle(theme.text)
    }
}

/// The most listened over its bars
private struct ReplayChart: View {
    private static let height: CGFloat = 100

    let minutes: [Int]
    let spacing: CGFloat
    let title: (Int) -> String
    let label: (Int) -> String

    var body: some View {
        // The first of any tie
        let best = minutes.indices.max { minutes[$0] < minutes[$1] } ?? 0
        VStack(alignment: .leading, spacing: 16) {
            PeakLine(title: title(best), minutes: minutes[best])
            ReplayBars(minutes: minutes, best: best, height: Self.height, spacing: spacing, label: label)
                // The busiest is read above
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Metrics.pagePadding)
    }
}

/// Minutes by hour of the day, midnight first
private struct ReplayClock: View {
    let minutes: [Int]

    var body: some View {
        ReplayChart(minutes: minutes, spacing: 3) { String(localized: "Most around \(Self.hour($0))") } label: {
            $0 % 6 == 0 ? Self.hour($0) : " "
        }
    }

    /// In GMT, so a clock change day never skips an hour
    private static func hour(_ hour: Int) -> String {
        Date(timeIntervalSinceReferenceDate: Double(hour) * 3600).formatted(Date.FormatStyle(timeZone: .gmt).hour())
    }
}

extension Calendar {
    /// The symbol `index` days on from the first weekday
    fileprivate func weekday(_ index: Int, of symbols: [String]) -> String {
        symbols[(firstWeekday - 1 + index) % symbols.count]
    }
}

/// Minutes by weekday, the phone's first weekday first
private struct ReplayWeek: View {
    let minutes: [Int]

    var body: some View {
        let calendar = Calendar.autoupdatingCurrent
        let names = calendar.standaloneWeekdaySymbols
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        ReplayChart(minutes: minutes, spacing: 8) { calendar.weekday($0, of: names) } label: { calendar.weekday($0, of: symbols) }
    }
}

/// A month's days shaded by minutes, weeks starting as the phone's calendar does
private struct ReplayCalendar: View {
    /// So a wide display keeps a month short
    private static let widest: CGFloat = 420

    let month: ReplayMonth
    /// As far as the last day kept
    let minutes: [Int]

    @Environment(\.theme) private var theme

    var body: some View {
        let calendar = Calendar.autoupdatingCurrent
        let first = calendar.date(from: DateComponents(year: month.year, month: month.month))
        let count = first.flatMap { calendar.range(of: .day, in: .month, for: $0)?.count } ?? minutes.count
        let blanks = first.map { (calendar.component(.weekday, from: $0) - calendar.firstWeekday + 7) % 7 } ?? 0
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let peak = Double(max(minutes.max() ?? 0, 1))
        let best = minutes.indices.max { minutes[$0] < minutes[$1] } ?? 0
        let day = calendar.date(from: DateComponents(year: month.year, month: month.month, day: best + 1))
        VStack(alignment: .leading, spacing: 16) {
            PeakLine(title: day?.formatted(.dateTime.weekday(.wide).day().month(.wide)) ?? "", minutes: minutes[best])
            VStack(spacing: 4) {
                // Matches the grid's columns, as both share the width equally
                HStack(spacing: 4) {
                    ForEach(symbols.indices, id: \.self) { index in
                        Text(calendar.weekday(index, of: symbols))
                            .scaledFont(11, weight: .semibold)
                            .foregroundStyle(theme.textSecondary)
                            .frame(maxWidth: .infinity)
                    }
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 4) {
                    // Below zero are the days before the first
                    ForEach(-blanks..<count, id: \.self) { index in
                        let heard = minutes.indices.contains(index) ? minutes[index] : 0
                        RoundedRectangle(cornerRadius: 4)
                            .fill(heard > 0 ? theme.accent.opacity(0.25 + 0.75 * Double(heard) / peak) : theme.ink.opacity(index < 0 ? 0 : 0.08))
                            .aspectRatio(1, contentMode: .fit)
                            .overlay {
                                if index >= 0 {
                                    Text((index + 1).formatted())
                                        .scaledFont(11, weight: .semibold)
                                        .foregroundStyle(heard > 0 ? theme.text : theme.textSecondary)
                                }
                            }
                    }
                }
            }
            .frame(maxWidth: Self.widest)
            // The biggest day is read above
            .accessibilityHidden(true)
        }
        .padding(.horizontal, Metrics.pagePadding)
    }
}

private struct MilestoneTiles: View {
    struct Tile {
        let value: String
        let label: String
    }

    let tiles: [Tile]

    @Environment(\.theme) private var theme

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], alignment: .leading, spacing: 10) {
            ForEach(tiles.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 2) {
                    Text(tiles[index].value)
                        .scaledFont(20, weight: .bold)
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text(tiles[index].label)
                        .scaledFont(13, weight: .semibold)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(theme.elevated, in: RoundedRectangle(cornerRadius: Theme.panelRadius))
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, Metrics.pagePadding)
    }
}
