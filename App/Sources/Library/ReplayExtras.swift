import SwiftUI
import YTMCore

/// Precomputed chart data, built off the main actor
private nonisolated struct ReplayChartData: Equatable, Sendable {
    let minutes: [Int]
    let best: Int
    let bestMinutes: Int
    let peakTitle: String
    let labels: [String]
}

/// Precomputed month grid data, built off the main actor
private nonisolated struct ReplayCalendarData: Equatable, Sendable {
    let count: Int
    let blanks: Int
    let minutes: [Int]
    let bestMinutes: Int
    let peak: Double
    let peakTitle: String
    let weekdays: [String]
    let dayLabels: [String]
}

/// Preformatted milestone card data, built off the main actor
nonisolated struct MilestoneTile: Equatable, Sendable {
    let value: String
    let label: String
}

/// Worked out off the main actor with the summary
nonisolated struct ReplayExtras: Equatable, Sendable {
    /// Twenty four, nil for plays from before hours were kept
    fileprivate let clock: ReplayChartData?
    /// A month period's days, nil for others or with none kept
    fileprivate let days: ReplayCalendarData?
    /// Seven, the phone's first weekday first, nil under two heard, as one bar only repeats the summary
    fileprivate let weekdays: ReplayChartData?
    /// Against as many days just before
    fileprivate let changeTile: MilestoneTile?

    private static let hourStyle = Date.FormatStyle(timeZone: .gmt).hour()
    private static let peakDayStyle = Date.FormatStyle().weekday(.wide).day().month(.wide)
    private static let yearOverYearStyle: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0)).sign(strategy: .always())

    init(_ stats: ReplayStats, period: ReplayPeriod, calendar: Calendar, change periodChange: (change: Double, days: Int)?) {
        let clockMinutes = stats.minutesByHour(of: period)
        if clockMinutes.contains(where: { $0 > 0 }) {
            let best = Self.bestIndex(in: clockMinutes)
            let labels = (0..<clockMinutes.count).map { $0 % 6 == 0 ? Self.formatHour($0) : " " }
            clock = ReplayChartData(
                minutes: clockMinutes, best: best, bestMinutes: clockMinutes[best],
                peakTitle: String(localized: "Most around \(Self.formatHour(best))"), labels: labels
            )
        } else {
            clock = nil
        }

        let shortSymbols = calendar.veryShortStandaloneWeekdaySymbols
        let weekMinutes = stats.minutesByWeekday(of: period, calendar: calendar)
        if weekMinutes.count(where: { $0 > 0 }) > 1 {
            let best = Self.bestIndex(in: weekMinutes)
            let names = calendar.standaloneWeekdaySymbols
            let labels = (0..<weekMinutes.count).map { calendar.weekday($0, of: shortSymbols) }
            weekdays = ReplayChartData(
                minutes: weekMinutes, best: best, bestMinutes: weekMinutes[best],
                peakTitle: calendar.weekday(best, of: names), labels: labels
            )
        } else {
            weekdays = nil
        }

        if let change = periodChange {
            let value = Self.formatYearOverYear(change.change)
            changeTile = MilestoneTile(value: value, label: String(localized: "Against the \(change.days) days before"))
        } else {
            changeTile = nil
        }

        if case .month(let month) = period {
            let dayMinutes = stats.minutesByDay(of: month)
            if dayMinutes.contains(where: { $0 > 0 }) {
                let first = calendar.date(from: DateComponents(year: month.year, month: month.month))
                let count = first.flatMap { calendar.range(of: .day, in: .month, for: $0)?.count } ?? dayMinutes.count
                let blanks = first.map { (calendar.component(.weekday, from: $0) - calendar.firstWeekday + 7) % 7 } ?? 0
                let best = Self.bestIndex(in: dayMinutes)
                let peak = Double(max(dayMinutes[best], 1))
                let bestDay = calendar.date(from: DateComponents(year: month.year, month: month.month, day: best + 1))
                let peakTitle = bestDay?.formatted(Self.peakDayStyle) ?? ""
                let weekdayHeaders = shortSymbols.indices.map { calendar.weekday($0, of: shortSymbols) }
                let dayLabels = (1...max(count, 1)).map { $0.formatted() }
                days = ReplayCalendarData(
                    count: count, blanks: blanks, minutes: dayMinutes, bestMinutes: dayMinutes[best],
                    peak: peak, peakTitle: peakTitle, weekdays: weekdayHeaders, dayLabels: dayLabels
                )
            } else {
                days = nil
            }
        } else {
            days = nil
        }
    }

    static func milestoneTiles(_ milestones: ReplayMilestones) -> [MilestoneTile] {
        var tiles: [MilestoneTile] = []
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

    /// The first of any tie
    private static func bestIndex(in minutes: [Int]) -> Int {
        minutes.indices.max { minutes[$0] < minutes[$1] } ?? 0
    }

    /// In GMT, so a clock change day never skips an hour
    static func formatHour(_ hour: Int) -> String {
        Date(timeIntervalSinceReferenceDate: Double(((hour % 24) + 24) % 24) * 3600).formatted(hourStyle)
    }

    /// Signed whole-percent change shared across Replay summaries and Story slides
    static func formatYearOverYear(_ ratio: Double) -> String {
        ratio.formatted(yearOverYearStyle)
    }
}

/// Each part left out with nothing to show
struct ReplayExtrasView: View, Equatable {
    let extras: ReplayExtras?
    /// Apart, as they cover every month kept whatever the period
    let milestoneTiles: [MilestoneTile]

    var body: some View {
        if let days = extras?.days {
            SectionHeader(title: String(localized: "Calendar"), more: nil)
            ReplayCalendar(data: days)
        }
        if let clock = extras?.clock {
            SectionHeader(title: String(localized: "Listening clock"), more: nil)
            ReplayChart(data: clock, spacing: 3)
        }
        if let weekdays = extras?.weekdays {
            SectionHeader(title: String(localized: "Days of the week"), more: nil)
            ReplayChart(data: weekdays, spacing: 8)
        }
        let tiles = if let change = extras?.changeTile { milestoneTiles + [change] } else { milestoneTiles }
        if !tiles.isEmpty {
            SectionHeader(title: String(localized: "Milestones"), more: nil)
            MilestoneTiles(tiles: tiles)
        }
    }
}

/// Bars to scale, `best` in the accent, a label under each
private struct ReplayBars: View {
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
private struct ReplayChart: View, Equatable {
    private static let height: CGFloat = 100

    let data: ReplayChartData
    let spacing: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PeakLine(title: data.peakTitle, minutes: data.bestMinutes)
            ReplayBars(minutes: data.minutes, best: data.best, height: Self.height, spacing: spacing) { data.labels[$0] }
                // The busiest is read above
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Metrics.pagePadding)
    }
}

extension Calendar {
    /// The symbol `index` days on from the first weekday
    nonisolated fileprivate func weekday(_ index: Int, of symbols: [String]) -> String {
        symbols[(firstWeekday - 1 + index) % symbols.count]
    }
}

/// A month's days shaded by minutes, weeks starting as the phone's calendar does
private struct ReplayCalendar: View {
    /// So a wide display keeps a month short
    private static let widest: CGFloat = 420
    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)

    let data: ReplayCalendarData

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PeakLine(title: data.peakTitle, minutes: data.bestMinutes)
            VStack(spacing: 4) {
                // Matches the grid's columns, as both share the width equally
                HStack(spacing: 4) {
                    ForEach(data.weekdays.indices, id: \.self) { index in
                        Text(data.weekdays[index])
                            .scaledFont(11, weight: .semibold)
                            .foregroundStyle(theme.textSecondary)
                            .frame(maxWidth: .infinity)
                    }
                }
                LazyVGrid(columns: Self.columns, spacing: 4) {
                    // Below zero are the days before the first
                    ForEach(-data.blanks..<data.count, id: \.self) { index in
                        let heard = data.minutes.indices.contains(index) ? data.minutes[index] : 0
                        RoundedRectangle(cornerRadius: 4)
                            .fill(heard > 0 ? theme.accent.opacity(0.25 + 0.75 * Double(heard) / data.peak) : theme.ink.opacity(index < 0 ? 0 : 0.08))
                            .aspectRatio(1, contentMode: .fit)
                            .overlay {
                                if index >= 0 {
                                    Text(data.dayLabels[index])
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
    private static let columns = [GridItem(.adaptive(minimum: 150), spacing: 10)]

    let tiles: [MilestoneTile]

    @Environment(\.theme) private var theme

    var body: some View {
        LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 10) {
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
