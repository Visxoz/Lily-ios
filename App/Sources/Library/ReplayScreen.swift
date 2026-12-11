import SwiftUI
import YTMCore
import YTMPlayback

/// From the phone's own plays, so it works offline
struct ReplayScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let replay = app.player.replay
        Group {
            if replay.stats.isEmpty {
                PageStatus(phase: .empty("Play some music and your Replay builds here."), tint: Theme.routeTint(.replay))
                    .overlay(alignment: .bottom) { ImportHistoryRow().padding(.bottom, Metrics.pageBottom) }
            } else {
                ReplayContent(replay: replay)
            }
        }
        .navigationTitle("Replay")
    }
}

private struct ReplayContent: View {
    /// Songs, artists and albums each
    private static let top = 10

    let replay: ReplayStore

    @Environment(\.theme) private var theme
    /// Nil for this month
    @State private var chosen: ReplayPeriod?
    /// Off the main actor, all time runs to thousands of songs
    @State private var summary: ReplaySummary?
    @State private var extras: ReplayExtras?
    @State private var milestones: ReplayMilestones?

    private struct Shown: Hashable {
        let period: ReplayPeriod
        let revision: Int
    }

    var body: some View {
        let calendar = Calendar.autoupdatingCurrent
        let current = ReplayMonth(.now, calendar: calendar)
        let period = chosen ?? .month(current)
        let story: (year: Int, summary: ReplaySummary)? = if case .year(let year) = period, let summary, summary.plays > 0 { (year, summary) } else { nil }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    if let summary {
                        let minutes = Text("\(summary.minutes) minutes listened").fontWeight(.bold)
                        let plays = Text(Formatting.plays(summary.plays)).foregroundStyle(theme.textSecondary)
                        let line = if summary.partial {
                            minutes
                        } else if summary.plays == 0 {
                            Text("Nothing played yet")
                        } else {
                            Text(joining: [minutes, Text(verbatim: "  •  "), plays])
                        }
                        line
                            .scaledFont(14)
                            .foregroundStyle(theme.text)
                        if summary.partial {
                            Text("Top songs aren't kept this far back, so only time listened shows here.")
                                .scaledFont(13)
                                .foregroundStyle(theme.textSecondary)
                        }
                    }
                    PeriodRow(
                        menu: ChoiceMenu(
                            label: "Period",
                            choices: Self.choices(period, stats: replay.stats, current: current, calendar: calendar),
                            selection: Binding { period } set: { choose($0, over: period) }
                        ),
                        story: story,
                        replay: replay
                    ) { choose(.days($0), over: period) }
                }
                .padding(.horizontal, Metrics.pagePadding)
                .padding(.top, 8)
                if let summary {
                    // Width unused, keyed by title so a missing section moves none
                    ForEach(Self.sections(summary), id: \.title) { SectionRows(section: $0, width: 0) }
                }
                ReplayExtrasView(extras: extras, milestones: milestones)
                ImportHistoryRow()
                    .padding(.top, 40)
                ClearRow()
            }
            .padding(.bottom, Metrics.pageBottom)
        }
        .tracksScroll()
        .background(alignment: .top) {
            PageTint(colour: Theme.routeTint(.replay), top: 0)
                .ignoresSafeArea(edges: .top)
        }
        .background(theme.panel)
        .task(id: Shown(period: period, revision: replay.revision)) {
            let (found, more) = await offMain { [stats = replay.stats, top = Self.top] in
                (stats.summary(of: period, top: top), ReplayExtras(stats, period: period))
            }
            if !Task.isCancelled {
                summary = found
                extras = more
            }
        }
        .task(id: replay.revision) {
            let found = await offMain { [stats = replay.stats] in stats.milestones(now: .now, calendar: calendar, top: 3) }
            if !Task.isCancelled { milestones = found }
        }
    }

    /// Blank until the new period loads, never stale numbers
    private func choose(_ new: ReplayPeriod, over period: ReplayPeriod) {
        if new != period {
            summary = nil
            extras = nil
        }
        chosen = new
    }

    /// Recent days first, then months and years, and a picked range that's none of them last
    private static func choices(
        _ period: ReplayPeriod, stats: ReplayStats, current: ReplayMonth, calendar: Calendar
    ) -> [(value: ReplayPeriod, title: LocalizedStringResource)] {
        let now = Date.now
        func days(_ from: Date?, _ through: Date?) -> ReplayDays? {
            guard let from, let through else { return nil }
            return ReplayDays(from: from, through: through, calendar: calendar)
        }
        func back(_ count: Int, from date: Date?) -> Date? {
            date.flatMap { calendar.date(byAdding: .day, value: -count, to: $0) }
        }
        let week = calendar.dateInterval(of: .weekOfYear, for: now)?.start
        let recent: [(days: ReplayDays?, title: LocalizedStringResource)] = [
            (days(now, now), "Today"),
            (days(back(1, from: now), back(1, from: now)), "Yesterday"),
            (days(week, now), "This week"),
            (days(back(7, from: week), back(1, from: week)), "Last week"),
        ]
        var choices: [(value: ReplayPeriod, title: LocalizedStringResource)] = []
        // This week is just today on its first day
        for (range, title) in recent {
            if let range, !choices.contains(where: { $0.value == .days(range) }) { choices.append((.days(range), title)) }
        }
        let periods: [(value: ReplayPeriod, title: LocalizedStringResource)] = stats.periods(now: now, calendar: calendar).map {
            ($0, "\(Self.title($0, current: current, calendar: calendar))")
        }
        choices += periods
        if !choices.contains(where: { $0.value == period }) { choices.append((period, "\(Self.title(period, current: current, calendar: calendar))")) }
        return choices
    }

    private static func sections(_ summary: ReplaySummary) -> [YTMCore.Section] {
        [
            YTMCore.Section.tracks(String(localized: "Top songs"), summary.songs, mode: .section),
            YTMCore.Section.cards(String(localized: "Top artists"), summary.artists, layout: .carousel),
            YTMCore.Section.cards(String(localized: "Top albums"), summary.albums, layout: .carousel),
        ].compactMap(\.self)
    }

    private static func title(_ period: ReplayPeriod, current: ReplayMonth, calendar: Calendar) -> String {
        switch period {
        case .month(current): String(localized: "This month")
        case .year(current.year): String(localized: "This year")
        case .allTime: String(localized: "All time")
        case .month(let month):
            calendar.date(from: DateComponents(year: month.year, month: month.month))?.formatted(.dateTime.month(.wide).year()) ?? ""
        case .year(let year): String(year)
        case .days(let days) where days.from == days.through: days.from.formatted(date: .abbreviated, time: .omitted)
        case .days(let days): (days.from..<days.through).formatted(.interval.day().month(.abbreviated).year())
        }
    }
}

/// Own view, so the cover doesn't recompute the page, and held outside the layouts so changing layout keeps it open
private struct PeriodRow: View {
    let menu: ChoiceMenu<ReplayPeriod, PillLabel>
    /// A year with plays, the only kind with a story
    let story: (year: Int, summary: ReplaySummary)?
    let replay: ReplayStore
    let pick: (ReplayDays) -> Void

    @State private var playing = false
    @State private var picking = false

    var body: some View {
        // Stacked when a long translation at a large text size won't fit in a row
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { pills }
            VStack(alignment: .leading, spacing: 8) { pills }
        }
        .sheet(isPresented: $picking) { ReplayRangeSheet(pick: pick) }
        // Closed should the story go
        .fullScreenCover(isPresented: Binding { playing && story != nil } set: { playing = $0 }) {
            if let story { ReplayStory(year: story.year, summary: story.summary, replay: replay) }
        }
        // So it doesn't reopen by itself when a year with plays is back
        .onChange(of: story == nil) { _, gone in if gone { playing = false } }
    }

    @ViewBuilder private var pills: some View {
        menu
        PillButton(title: "Choose dates", small: true) { picking = true }
        if story != nil {
            PillButton(title: "Play your story", primary: true, small: true) { playing = true }
        }
    }
}

/// Own view, so the dialog doesn't recompute the page
private struct ClearRow: View {
    @Environment(AppModel.self) private var app
    @State private var confirming = false

    var body: some View {
        SettingRow(label: "Clear Replay", detail: "Replay is kept on this phone only.") {
            PillButton(title: "Clear", small: true) { confirming = true }
        }
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.top, 40)
        .confirmationDialog("Clear Replay?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Clear", role: .destructive) { app.player.replay.clear() }
        } message: {
            Text("This can't be undone.")
        }
    }
}
