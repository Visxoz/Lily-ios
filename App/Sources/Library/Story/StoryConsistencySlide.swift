import SwiftUI
import YTMCore

/// Listening cadence slide pairing frosted stat cards with a luminous acoustic visualiser
struct StoryConsistencySlide: View {
    let consistency: ReplayYearStory.Consistency
    let monthNarrowNames: [String]
    let palette: StorySlidePalette
    let shown: Bool

    @Environment(\.storyCompact) private var compact

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: compact ? 4 : 8)

            VStack(alignment: .leading, spacing: compact ? 6 : 8) {
                StoryKicker(icon: .replay, text: "Consistency", colour: palette.accent)
                Text("Day after day.")
                    .pageTitle(compact ? 30 : 34)
                    .foregroundStyle(palette.headlineGradient)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            .storyEntrance(step: 0, shown: shown)

            statCards
                .padding(.top, compact ? 12 : 18)
                .storyEntrance(step: 1, shown: shown)

            visualiserStage
                .padding(.top, compact ? 12 : 18)
                .accessibilityHidden(true)
                .storyEntrance(step: 2, shown: shown)

            if let footer = footerText {
                footerPill(footer)
                    .padding(.top, compact ? 10 : 16)
                    .storyEntrance(step: 3, shown: shown)
            }

            Spacer(minLength: compact ? 4 : 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statCards: some View {
        let showStreak = consistency.longestStreak >= 2
        let showWeekdayFallback = !showStreak && !consistency.bestWeekdayName.isEmpty
        let statSize: CGFloat = compact ? 44 : 56
        let padding: CGFloat = compact ? 11 : 14

        return HStack(alignment: .top, spacing: 10) {
            metricCard(
                value: consistency.activeDays,
                style: palette.text,
                unit: activeDaysUnit,
                detail: Text(
                    "of \(consistency.elapsedDays)",
                    comment: "Denominator below active days on the consistency slide, reorder naturally for languages like Japanese or Turkish that put the total first"
                ),
                detailColour: palette.textSecondary.opacity(0.84),
                statSize: statSize,
                padding: padding,
                accentRim: false
            )
            .accessibilityLabel(Text("\(consistency.activeDays) of \(consistency.elapsedDays) active days"))

            if showStreak {
                metricCard(
                    value: consistency.longestStreak,
                    style: palette.accentGradient,
                    unit: dayStreakUnit,
                    detail: Text("longest run"),
                    detailColour: palette.accent,
                    statSize: statSize,
                    padding: padding,
                    accentRim: true
                )
                .accessibilityLabel(Text("\(consistency.longestStreak) day streak, longest run"))
            } else if showWeekdayFallback {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: consistency.bestWeekdayName)
                        .pageTitle(compact ? 24 : 28)
                        .foregroundStyle(palette.accentGradient)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.top, 8)
                    Text("top weekday")
                        .scaledFont(13, weight: .semibold)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.68)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(padding)
                .storyCardSurface(palette: palette, cornerRadius: 16, accentRim: true)
                .accessibilityElement(children: .combine)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func metricCard<S: ShapeStyle>(
        value: Int, style: S, unit: String, detail: Text, detailColour: Color,
        statSize: CGFloat, padding: CGFloat, accentRim: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: value.formatted(.number))
                .storyStat(statSize)
                .foregroundStyle(style)
            Text(verbatim: unit)
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.68)
            detail
                .storyTelemetry(11, weight: accentRim ? .semibold : .medium)
                .foregroundStyle(detailColour)
                .lineLimit(1)
                .minimumScaleFactor(0.68)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(padding)
        .storyCardSurface(palette: palette, cornerRadius: 16, accentRim: accentRim)
        .accessibilityElement(children: .combine)
    }

    private var visualiserStage: some View {
        let weekCount = max(consistency.weeklyIntensity.count, 1)
        let monthCount = max(monthNarrowNames.count, 1)
        return VStack(spacing: 8) {
            AcousticPulseBars(
                weeks: consistency.weeklyIntensity,
                streakRange: consistency.streakWeekRange,
                palette: palette,
                shown: shown
            )
            .frame(maxWidth: .infinity)
            .frame(height: compact ? 96 : 118)

            HStack(spacing: 0) {
                ForEach(monthNarrowNames.indices, id: \.self) { month in
                    let highlighted = monthOverlapsStreak(month: month, monthCount: monthCount, weekCount: weekCount)
                    Text(verbatim: monthNarrowNames[month])
                        .storyTelemetry(10, weight: highlighted ? .bold : .semibold)
                        .foregroundStyle(highlighted ? palette.accent : palette.textSecondary.opacity(0.84))
                        .frame(maxWidth: .infinity)
                        .lineLimit(1)
                }
            }
        }
        // Keep the canvas bars and month rail locked left-to-right so streak brackets align in RTL locales
        .environment(\.layoutDirection, .leftToRight)
        .padding(.horizontal, 12)
        .padding(.top, compact ? 10 : 12)
        .padding(.bottom, compact ? 8 : 10)
        .storyCardSurface(palette: palette, cornerRadius: 18)
    }

    private func monthOverlapsStreak(month: Int, monthCount: Int, weekCount: Int) -> Bool {
        guard let range = consistency.streakWeekRange, weekCount > 0, monthCount > 0 else { return false }
        let startWeek = Int(floor(Double(month) * Double(weekCount) / Double(monthCount)))
        let endWeek = max(startWeek, Int(ceil(Double(month + 1) * Double(weekCount) / Double(monthCount))) - 1)
        return range.overlaps(startWeek...endWeek)
    }

    private func footerPill(_ footer: LocalizedStringResource) -> some View {
        HStack(spacing: 8) {
            IconView(icon: .clock, size: 14, colour: palette.accent)
            Text(plain: footer)
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .storyPillSurface(palette: palette)
        .accessibilityElement(children: .combine)
    }

    /// Passes the count so inflected locales pluralise cleanly beneath the large figure
    private var activeDaysUnit: String {
        String(
            localized: "story.consistency.activeDaysUnit",
            defaultValue: "\(consistency.activeDays) active days",
            comment: "Unit label below the active days counter on the consistency slide, omit the count in translations because the figure sits above"
        )
    }

    /// Passes the count so inflected locales pluralise cleanly beneath the streak figure
    private var dayStreakUnit: String {
        String(
            localized: "story.consistency.dayStreakUnit",
            defaultValue: "\(consistency.longestStreak) day streak",
            comment: "Unit label below the longest streak counter on the consistency slide, omit the count in translations because the figure sits above"
        )
    }

    private var footerText: LocalizedStringResource? {
        if consistency.longestStreak >= 2, !consistency.bestWeekdayName.isEmpty {
            return "Top weekday: \(consistency.bestWeekdayName)"
        }
        if consistency.longestStreak < 2, consistency.elapsedDays > 0 {
            let share = Double(consistency.activeDays) / Double(consistency.elapsedDays)
            return "Active \(StoryFormatting.percent(share)) of the year"
        }
        return nil
    }
}

/// What the baked pulse bars depend on, so the cache rebuilds only when one changes
private struct PulseKey: Equatable {
    let size: CGSize
    let weeks: [Double]
    let streakRange: ClosedRange<Int>?
}

/// Pre-baked static acoustic cadence bars revealed by a hardware-scissored width clip
private struct AcousticPulseBars: View {
    private static let levelOpacities: [Double] = [0.30, 0.52, 0.74, 0.92]

    let weeks: [Double]
    let streakRange: ClosedRange<Int>?
    let palette: StorySlidePalette
    let shown: Bool

    @Environment(\.storyInstant) private var instant
    /// Bakes pulse paths inside Canvas without extra view passes
    @State private var cache = StoryBakeCache<PulseKey, BakedPulsePaths>()

    var body: some View {
        let revealed = instant || shown
        GeometryReader { proxy in
            Canvas { context, size in
                guard size.width > 0, size.height > 0, !weeks.isEmpty else { return }
                let key = PulseKey(size: size, weeks: weeks, streakRange: streakRange)
                draw(cache.resolve(key) { BakedPulsePaths.build($0) }, in: &context)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .frame(width: revealed ? proxy.size.width : 0, height: proxy.size.height, alignment: .leading)
            .clipped()
            .animation(StoryMotion.chartReveal(instant: instant)?.delay(0.14), value: shown)
        }
    }

    private func draw(_ paths: BakedPulsePaths, in context: inout GraphicsContext) {
        let top = CGPoint(x: 0, y: paths.topY)
        let base = CGPoint(x: 0, y: paths.baselineY)

        if !paths.streakRibbon.isEmpty {
            let ribbon = Gradient(colors: [palette.glowColour.opacity(0.30), palette.accent.opacity(0.14), palette.secondaryAccent.opacity(0.04)])
            context.fill(paths.streakRibbon, with: .linearGradient(ribbon, startPoint: top, endPoint: base))
        }
        if !paths.baseline.isEmpty {
            context.stroke(paths.baseline, with: .color(palette.hairline), lineWidth: 0.5)
        }
        if !paths.quietTicks.isEmpty {
            context.fill(paths.quietTicks, with: .color(palette.barTrack))
        }
        for index in paths.levelPaths.indices where !paths.levelPaths[index].isEmpty {
            let alpha = Self.levelOpacities[index]
            let fill = Gradient(colors: [palette.accent.opacity(alpha), palette.secondaryAccent.opacity(alpha * 0.86)])
            context.fill(paths.levelPaths[index], with: .linearGradient(fill, startPoint: top, endPoint: base))
        }
        if !paths.streakGlow.isEmpty {
            context.fill(paths.streakGlow, with: .color(palette.glowColour.opacity(0.28)))
        }
        if !paths.streakBars.isEmpty {
            let streakFill = Gradient(colors: [palette.theme.onColour.opacity(0.95), palette.accent, palette.secondaryAccent])
            context.fill(paths.streakBars, with: .linearGradient(streakFill, startPoint: top, endPoint: base))
        }
        if !paths.bracket.isEmpty {
            context.stroke(paths.bracket, with: .color(palette.accent), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        if !paths.bracketDots.isEmpty {
            context.fill(paths.bracketDots, with: .color(palette.theme.onColour.opacity(0.92)))
        }
    }
}

/// Static vector geometry baked once per layout size so redraws allocate zero Paths
private struct BakedPulsePaths {
    let topY: CGFloat
    let baselineY: CGFloat
    let quietTicks: Path
    let levelPaths: [Path]
    let streakRibbon: Path
    let streakGlow: Path
    let streakBars: Path
    let baseline: Path
    let bracket: Path
    let bracketDots: Path

    static func build(_ key: PulseKey) -> BakedPulsePaths {
        let (size, weeks, streakRange) = (key.size, key.weeks, key.streakRange)
        let count = max(weeks.count, 1)
        let topInset: CGFloat = 18
        let baselineY = size.height - 6
        let maxBarHeight = max(12, baselineY - topInset - 4)
        let slotWidth = size.width / CGFloat(count)
        let barWidth = max(2.0, slotWidth - min(max(1.4, slotWidth * 0.34), 3.0))

        var quietTicks = Path()
        var levelPaths = Array(repeating: Path(), count: 4)
        var streakGlow = Path()
        var streakBars = Path()

        for index in 0..<weeks.count {
            let raw = min(max(weeks[index], 0), 1)
            let x = CGFloat(index) * slotWidth + (slotWidth - barWidth) / 2
            let isStreak = streakRange?.contains(index) ?? false
            if raw <= 0.01, !isStreak {
                let rect = CGRect(x: x, y: baselineY - 4, width: barWidth, height: 4)
                quietTicks.addClampedRoundedRect(rect, cornerRadius: barWidth / 2)
            } else {
                // Keep quiet streak weeks legible so the bracketed run reads as one continuous phrase
                let level = max(raw, isStreak ? 0.28 : 0)
                let height = max(8, maxBarHeight * CGFloat(0.16 + 0.84 * level))
                let rect = CGRect(x: x, y: baselineY - height, width: barWidth, height: height)
                if isStreak {
                    streakBars.addClampedRoundedRect(rect, cornerRadius: barWidth / 2)
                    let glow = rect.insetBy(dx: -1.5, dy: -1.5)
                    streakGlow.addClampedRoundedRect(glow, cornerRadius: glow.width / 2)
                } else {
                    levelPaths[min(3, Int(raw * 4))].addClampedRoundedRect(rect, cornerRadius: barWidth / 2)
                }
            }
        }

        var baseline = Path()
        let lineY = baselineY + 2
        baseline.move(to: CGPoint(x: 0, y: lineY))
        baseline.addLine(to: CGPoint(x: size.width, y: lineY))
        for quarter in 0...4 {
            let tickX = min(max(CGFloat(quarter) / 4 * size.width, 0.5), size.width - 0.5)
            baseline.move(to: CGPoint(x: tickX, y: lineY))
            baseline.addLine(to: CGPoint(x: tickX, y: lineY + 3.5))
        }

        var streakRibbon = Path()
        var bracket = Path()
        var bracketDots = Path()
        if let range = streakRange, !weeks.isEmpty {
            let lower = max(0, min(range.lowerBound, count - 1))
            let upper = max(lower, min(range.upperBound, count - 1))
            let rawLeft = CGFloat(lower) * slotWidth + (slotWidth - barWidth) / 2
            let rawRight = CGFloat(upper) * slotWidth + (slotWidth + barWidth) / 2
            let centreX = (rawLeft + rawRight) / 2
            let span = max(rawRight - rawLeft, max(12, barWidth * 3))
            let left = max(1, min(centreX - span / 2, size.width - span - 1))
            let right = min(size.width - 1, left + span)

            let ribbonLeft = max(0, left - 4)
            let ribbonRect = CGRect(x: ribbonLeft, y: topInset - 4, width: min(size.width - ribbonLeft, (right - left) + 8), height: max(4, baselineY - topInset + 4))
            streakRibbon.addClampedRoundedRect(ribbonRect, cornerRadius: 8)

            let bracketY: CGFloat = 5
            bracket.move(to: CGPoint(x: left, y: bracketY + 5))
            bracket.addLine(to: CGPoint(x: left, y: bracketY))
            bracket.addLine(to: CGPoint(x: right, y: bracketY))
            bracket.addLine(to: CGPoint(x: right, y: bracketY + 5))
            bracketDots.addCircle(center: CGPoint(x: centreX, y: bracketY), radius: 2)
        }

        return BakedPulsePaths(
            topY: topInset, baselineY: baselineY,
            quietTicks: quietTicks, levelPaths: levelPaths, streakRibbon: streakRibbon,
            streakGlow: streakGlow, streakBars: streakBars, baseline: baseline, bracket: bracket, bracketDots: bracketDots
        )
    }
}
