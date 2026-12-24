import SwiftUI
import YTMCore
import YTMPlayback

/// From the phone's own plays, so it works offline
struct ReplayScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.offPage) private var offPage
    @State private var lastEmpty: Bool?

    var body: some View {
        let replay = app.player.replay
        let isEmpty = offPage ? (lastEmpty ?? replay.isEmpty) : replay.isEmpty
        Group {
            if isEmpty {
                PageStatus(phase: .empty("Play some music and your Replay builds here."), tint: Theme.routeTint(.replay))
                    .overlay(alignment: .bottom) { ImportHistoryRow().padding(.bottom, Metrics.pageBottom) }
            } else {
                ReplayContent(replay: replay)
            }
        }
        .navigationTitle("Replay")
        .onChange(of: isEmpty, initial: true) { _, next in
            if lastEmpty != next { lastEmpty = next }
        }
    }
}

private struct ReplayContent: View {
    /// Songs, artists and albums each
    nonisolated private static let top = 10
    private static let maxCachedStories = 4
    private nonisolated static let monthYearStyle = Date.FormatStyle().month(.wide).year()

    let replay: ReplayStore

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.offPage) private var offPage
    /// Nil for this month
    @State private var chosen: ReplayPeriod?
    /// Last stamp applied, so returning from `offPage` without new plays skips `offMain` work
    @State private var loadedShown: Shown?
    /// Off the main actor, all time runs to thousands of songs
    @State private var summary: ReplaySummary?
    @State private var sections: [YTMCore.Section] = []
    @State private var extras: ReplayExtras?
    @State private var story: ReplayYearStory?
    @State private var storyCache: [Int: CachedStory] = [:]
    @State private var storyCacheOrder: [Int] = []
    @State private var milestoneTiles: [MilestoneTile] = []
    @State private var milestonesStamp: LoadStamp?
    @State private var periodChoices: [(value: ReplayPeriod, title: LocalizedStringResource)] = []
    @State private var choicesStamp: ChoicesStamp?
    /// Artist IDs YouTube confirmed have no portrait, so we don't ask again this visit
    @State private var confirmedMissingArtistIDs: Set<String> = []
    /// Offline misses or failed lookups, cleared once the phone reconnects or switches period
    @State private var skippedArtistIDs: Set<String> = []

    private nonisolated struct CalendarStamp: Hashable, Sendable {
        let identifier: Calendar.Identifier
        let timeZone: String
        let locale: String
        let firstWeekday: Int
        init(_ calendar: Calendar) {
            identifier = calendar.identifier
            timeZone = calendar.timeZone.identifier
            locale = calendar.locale?.identifier ?? ""
            firstWeekday = calendar.firstWeekday
        }
    }

    private nonisolated struct ChoicesStamp: Hashable, Sendable {
        let bulkRevision: Int
        let day: Date
        let calendar: CalendarStamp
    }

    private nonisolated struct LoadStamp: Hashable, Sendable {
        let revision: Int
        let choices: ChoicesStamp
    }

    private struct Shown: Hashable {
        let period: ReplayPeriod
        let stamp: LoadStamp
    }

    private struct ArtistArtKey: Hashable {
        let ids: [String]
        let online: Bool
    }

    private nonisolated struct CachedStory: Sendable {
        let stamp: LoadStamp
        let seconds: Int
        let plays: Int
        let yearOverYear: Double?
        let story: ReplayYearStory?
    }

    private nonisolated struct Loaded: Sendable {
        let summary: ReplaySummary
        let sections: [YTMCore.Section]
        let extras: ReplayExtras
        let storyEntry: CachedStory?
        let milestoneTiles: [MilestoneTile]?
        let choices: [(value: ReplayPeriod, title: LocalizedStringResource)]?
    }

    var body: some View {
        let calendar = Calendar.autoupdatingCurrent
        let now = Date.now
        let today = calendar.startOfDay(for: now)
        let current = ReplayMonth(now, calendar: calendar)
        let period = chosen ?? .month(current)
        // Skip observing `replay` while hidden under Now Playing, Replay Story or another tab
        let shown: Shown? = offPage ? nil : Shown(
            period: period,
            stamp: LoadStamp(
                revision: replay.revision,
                choices: ChoicesStamp(bulkRevision: replay.bulkRevision, day: today, calendar: CalendarStamp(calendar))
            )
        )
        // Instant single-item fallback before the off-main menu list lands
        let menuChoices = periodChoices.contains(where: { $0.value == period })
            ? periodChoices
            : periodChoices + [(period, "\(Self.title(period, current: current, calendar: calendar))")]
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    if let summary {
                        let minutes = Text("\(summary.minutes) minutes listened").fontWeight(.bold)
                        let plays = Text(Formatting.plays(summary.plays)).foregroundStyle(theme.textSecondary)
                        let line = if summary.partial { minutes } else if summary.plays == 0 { Text("Nothing played yet") } else { Text(joining: [minutes, Text(verbatim: "  •  "), plays]) }
                        line.scaledFont(14).foregroundStyle(theme.text)
                        if summary.partial {
                            Text("Top songs aren't kept this far back, so only time listened shows here.")
                                .scaledFont(13).foregroundStyle(theme.textSecondary)
                        }
                    }
                    PeriodRow(
                        menu: ChoiceMenu(
                            label: "Period",
                            choices: menuChoices,
                            selection: Binding { period } set: { choose($0, over: period, currentYear: current.year, today: today, calendar: calendar) }
                        )
                    ) { choose(.days($0), over: period, currentYear: current.year, today: today, calendar: calendar) }
                    ReplayStoryEntry(story: story)
                }
                .padding(.horizontal, Metrics.pagePadding)
                .padding(.top, 8)
                if !sections.isEmpty {
                    // Width unused, keyed by title so a missing section moves none
                    ForEach(sections, id: \.title) { SectionRows(section: $0, width: 0) }
                }
                ReplayExtrasView(extras: extras, milestoneTiles: milestoneTiles)
                ImportHistoryRow().padding(.top, 40)
                ClearRow()
            }
            .padding(.bottom, Metrics.pageBottom)
        }
        .tracksScroll()
        .background(alignment: .top) { PageTint(colour: Theme.routeTint(.replay), top: 0).ignoresSafeArea(edges: .top) }
        .background(theme.panel)
        .task(id: shown) {
            guard let shown, loadedShown != shown else { return }
            let stamp = shown.stamp
            let choicesKey = stamp.choices
            let needsMilestones = milestonesStamp != stamp
            let needsChoices = choicesStamp != choicesKey || !periodChoices.contains(where: { $0.value == period })
            let cachedYearStory: CachedStory? = if case .year(let year) = period { storyCache[year] } else { nil }
            let currentYear = current.year
            let loaded: Loaded? = await offMain { [stats = replay.stats] in
                guard !Task.isCancelled else { return nil }
                let found = stats.summary(of: period, top: Self.top)
                guard !Task.isCancelled else { return nil }
                let periodChange = stats.change(of: period, now: now, calendar: calendar)
                guard !Task.isCancelled else { return nil }
                let storyEntry: CachedStory?
                if case .year(let year) = period {
                    // Only from December, as a younger year is up against the end of the last one, not all of it
                    let yoy = periodChange.flatMap { $0.days >= 334 ? $0.change : nil }
                    let yearSeconds = stats.totalSeconds(for: year)
                    let sameRevision = cachedYearStory?.stamp == stamp
                    // Past years survive live plays unless bulk data, exact seconds, plays or year-over-year shifted
                    let unchangedPast = cachedYearStory?.stamp.choices == choicesKey
                        && year < currentYear
                        && cachedYearStory?.seconds == yearSeconds
                        && cachedYearStory?.plays == found.plays
                        && cachedYearStory?.yearOverYear == yoy
                    let resolved: ReplayYearStory? = if sameRevision || unchangedPast, let cachedYearStory {
                        cachedYearStory.story
                    } else {
                        stats.yearStory(for: year, now: now, calendar: calendar, yearOverYear: .some(yoy))
                    }
                    storyEntry = CachedStory(stamp: stamp, seconds: yearSeconds, plays: found.plays, yearOverYear: yoy, story: resolved)
                } else {
                    storyEntry = nil
                }
                guard !Task.isCancelled else { return nil }
                let extras = ReplayExtras(stats, period: period, calendar: calendar, change: periodChange)
                guard !Task.isCancelled else { return nil }
                let milestoneTiles = needsMilestones ? ReplayExtras.milestoneTiles(stats.milestones(now: now, calendar: calendar, top: 3)) : nil
                guard !Task.isCancelled else { return nil }
                let choices = needsChoices ? Self.choices(period, stats: stats, current: current, now: now, calendar: calendar) : nil
                return Loaded(
                    summary: found, sections: Self.sections(found), extras: extras,
                    storyEntry: storyEntry, milestoneTiles: milestoneTiles, choices: choices
                )
            }
            guard !Task.isCancelled, let loaded else { return }
            purgeStaleStories(for: choicesKey)
            // Pick up any portraits stored while `offMain` ran so a live play never wipes them out
            let lookup: (String) -> String? = { replay.stats.artistThumbnail(for: $0) }
            let resolvedSummary = loaded.summary.applyingArtistThumbnails(lookup)
            summary = resolvedSummary ?? loaded.summary
            sections = resolvedSummary.map(Self.sections) ?? loaded.sections
            extras = loaded.extras
            if case .year(let year) = period, let entry = loaded.storyEntry {
                let resolvedStory = entry.story?.applyingArtistThumbnails(lookup)
                let finalEntry = resolvedStory.map {
                    CachedStory(
                        stamp: entry.stamp, seconds: entry.seconds, plays: entry.plays,
                        yearOverYear: entry.yearOverYear, story: $0
                    )
                } ?? entry
                cacheStory(finalEntry, for: year)
                story = finalEntry.story
            } else {
                story = nil
            }
            if let tiles = loaded.milestoneTiles { milestoneTiles = tiles; milestonesStamp = stamp }
            if let choices = loaded.choices { periodChoices = choices; choicesStamp = choicesKey }
            loadedShown = shown
        }
        .task(id: artistArtKey) { await resolveArtistArt() }
        // Only watch reachability while some artist still awaits a retry
        .onChange(of: skippedArtistIDs.isEmpty ? nil : app.player.downloads.online) { was, online in
            // Only a real reconnect, as a lookup failing while online would otherwise ask again forever
            if was == false, online == true { skippedArtistIDs.removeAll() }
        }
    }

    /// Nil while hidden or once every visible top artist has a portrait, avoiding unnecessary observation
    private var artistArtKey: ArtistArtKey? {
        guard !offPage, let summary else { return nil }
        let missing = summary.artists.compactMap { card in
            card.thumbnail == nil
                && !confirmedMissingArtistIDs.contains(card.id)
                && !skippedArtistIDs.contains(card.id)
                ? card.id : nil
        }
        guard !missing.isEmpty else { return nil }
        return ArtistArtKey(ids: missing, online: app.player.downloads.online != false)
    }

    /// Fills missing top artist portraits from memory, disk cache or lightweight header reads
    private func resolveArtistArt() async {
        guard let key = artistArtKey else { return }
        var resolved = app.cachedArtistThumbnails(for: key.ids)
        let remaining = key.ids.filter { resolved[$0] == nil }
        var confirmedMissing = Set<String>()
        if !remaining.isEmpty {
            let batch = await app.api.artistThumbnails(for: remaining, allowNetwork: key.online)
            guard !Task.isCancelled else { return }
            for (id, url) in batch.found { resolved[id] = url }
            confirmedMissing = batch.confirmedMissing
        }
        guard !Task.isCancelled else { return }
        if !confirmedMissing.isEmpty { confirmedMissingArtistIDs.formUnion(confirmedMissing) }
        if !resolved.isEmpty { replay.storeArtistThumbnails(resolved) }
        let lookup: (String) -> String? = { replay.stats.artistThumbnail(for: $0) }
        // Hold unresolved misses out of `artistArtKey` until reconnect so offline partial hits don't rescan disk
        for id in key.ids where lookup(id) == nil && !confirmedMissing.contains(id) {
            skippedArtistIDs.insert(id)
        }
        guard !resolved.isEmpty else { return }
        if let updated = summary?.applyingArtistThumbnails(lookup) {
            summary = updated
            sections = Self.sections(updated)
        }
        var activeStoryPatched = false
        for (year, entry) in storyCache {
            if let patched = entry.story?.applyingArtistThumbnails(lookup) {
                storyCache[year] = CachedStory(
                    stamp: entry.stamp, seconds: entry.seconds, plays: entry.plays,
                    yearOverYear: entry.yearOverYear, story: patched
                )
                if case .year(year) = chosen {
                    story = patched
                    activeStoryPatched = true
                }
            }
        }
        if !activeStoryPatched, let patched = story?.applyingArtistThumbnails(lookup) { story = patched }
    }

    /// Blank until the new period loads, reusing a cached year story immediately when its stamp still matches
    private func choose(_ new: ReplayPeriod, over period: ReplayPeriod, currentYear: Int, today: Date, calendar: Calendar) {
        if new != period {
            let choicesKey = ChoicesStamp(bulkRevision: replay.bulkRevision, day: today, calendar: CalendarStamp(calendar))
            let revision = replay.revision
            summary = nil; sections = []; extras = nil; loadedShown = nil
            if !skippedArtistIDs.isEmpty { skippedArtistIDs.removeAll() }
            purgeStaleStories(for: choicesKey)
            if case .year(let year) = new, let cached = storyCache[year],
               cached.stamp.revision == revision || year < currentYear {
                touchStoryCache(year)
                story = cached.story
            } else {
                story = nil
            }
        }
        chosen = new
    }

    private func purgeStaleStories(for context: ChoicesStamp) {
        let staleYears = storyCache.compactMap { $0.value.stamp.choices == context ? nil : $0.key }
        guard !staleYears.isEmpty else { return }
        for year in staleYears { storyCache.removeValue(forKey: year) }
        storyCacheOrder.removeAll { storyCache[$0] == nil }
    }

    private func cacheStory(_ entry: CachedStory, for year: Int) {
        storyCache[year] = entry
        touchStoryCache(year)
        while storyCacheOrder.count > Self.maxCachedStories { storyCache.removeValue(forKey: storyCacheOrder.removeFirst()) }
    }

    private func touchStoryCache(_ year: Int) {
        if let index = storyCacheOrder.firstIndex(of: year) { storyCacheOrder.remove(at: index) }
        storyCacheOrder.append(year)
    }

    /// Recent days first, then months and years, and a picked range that's none of them last
    nonisolated private static func choices(
        _ period: ReplayPeriod, stats: ReplayStats, current: ReplayMonth, now: Date, calendar: Calendar
    ) -> [(value: ReplayPeriod, title: LocalizedStringResource)] {
        func days(_ from: Date?, _ through: Date?) -> ReplayDays? {
            guard let from, let through else { return nil }
            return ReplayDays(from: from, through: through, calendar: calendar)
        }
        func back(_ count: Int, from date: Date?) -> Date? {
            date.flatMap { calendar.date(byAdding: .day, value: -count, to: $0) }
        }
        let week = calendar.dateInterval(of: .weekOfYear, for: now)?.start
        let yesterday = back(1, from: now)
        let recent: [(days: ReplayDays?, title: LocalizedStringResource)] = [
            (days(now, now), "Today"),
            (days(yesterday, yesterday), "Yesterday"),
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

    nonisolated private static func sections(_ summary: ReplaySummary) -> [YTMCore.Section] {
        [
            YTMCore.Section.tracks(String(localized: "Top songs"), summary.songs, mode: .section),
            YTMCore.Section.cards(String(localized: "Top artists"), summary.artists, layout: .carousel),
            YTMCore.Section.cards(String(localized: "Top albums"), summary.albums, layout: .carousel),
        ].compactMap(\.self)
    }

    nonisolated private static func title(_ period: ReplayPeriod, current: ReplayMonth, calendar: Calendar) -> String {
        switch period {
        case .month(current): String(localized: "This month")
        case .year(current.year): String(localized: "This year")
        case .allTime: String(localized: "All time")
        case .month(let month):
            calendar.date(from: DateComponents(year: month.year, month: month.month))?.formatted(Self.monthYearStyle) ?? ""
        case .year(let year): String(year)
        case .days(let days) where days.from == days.through: days.from.formatted(date: .abbreviated, time: .omitted)
        case .days(let days): (days.from..<days.through).formatted(.interval.day().month(.abbreviated).year())
        }
    }
}

/// Own view, so opening the date sheet never recomputes the page
private struct PeriodRow: View {
    let menu: ChoiceMenu<ReplayPeriod, PillLabel>
    let pick: (ReplayDays) -> Void

    @State private var picking = false

    var body: some View {
        // Stacked when a long translation at a large text size won't fit in a row
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { pills }
            VStack(alignment: .leading, spacing: 8) { pills }
        }
        .sheet(isPresented: $picking) { ReplayRangeSheet(pick: pick) }
    }

    @ViewBuilder private var pills: some View {
        menu
        PillButton(title: "Choose dates", small: true) { picking = true }
    }
}

/// Own view without theme observation so soundtrack accent changes never re-evaluate the presented story
private struct ReplayStoryEntry: View {
    /// Precomputed off-main for the chosen year so opening Replay never stalls
    let story: ReplayYearStory?

    @State private var openSession: ReplayStory.Launch?

    var body: some View {
        Group {
            if let story {
                ReplayStoryCard(story: story) { openSession = ReplayStory.Launch(story: story, fallbackAccent: $0) }
            }
        }
        .fullScreenCover(item: $openSession) { ReplayStory(launch: $0) }
        // Closed should the story go
        .onChange(of: story == nil) { _, gone in if gone { openSession = nil } }
    }
}

/// Separate card view so theme changes redraw only the button behind the cover
private struct ReplayStoryCard: View {
    let story: ReplayYearStory
    let open: (RGB) -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        FeedbackButton(feedback: .play) { open(theme.accentBlend(1)) } label: {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        IconView(icon: .sparkle, size: 12, colour: theme.accent)
                        Text("Replay \(String(story.year))")
                            .scaledFont(11, weight: .bold).tracking(1.1).textCase(.uppercase).foregroundStyle(theme.accent)
                    }
                    Text("Play your Replay").scaledFont(17, weight: .bold).foregroundStyle(theme.text)
                    Group {
                        if story.totalMinutes > 0 {
                            Text("\(story.totalMinutes) minutes listened")
                        } else {
                            Text(verbatim: Formatting.plays(story.totalPlays))
                        }
                    }
                    .scaledFont(13).monospacedDigit().foregroundStyle(theme.textSecondary)
                }
                Spacer(minLength: 8)
                Circle()
                    .fill(theme.accent)
                    .frame(width: 40, height: 40)
                    .overlay { IconView(icon: .play, size: 18, colour: theme.onColour) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background { ZStack { shape.fill(theme.elevated); shape.fill(theme.accentGradient.opacity(0.14)) } }
            .overlay { shape.strokeBorder(theme.accent.opacity(0.28), lineWidth: 0.75) }
            .contentShape(shape)
        }
        .buttonStyle(PressScale(scale: 0.98))
        .accessibilityElement(children: .combine)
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
