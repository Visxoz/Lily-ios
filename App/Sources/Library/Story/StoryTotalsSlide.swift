import SwiftUI
import YTMCore

/// Electric Cobalt studio telemetry slide with sculpted hero minutes, equaliser VU meter and frosted metric cards
struct StoryTotalsSlide: View {
    private struct TelemetryMetric: Identifiable {
        let id: String
        let icon: Icon
        let value: String
        let label: LocalizedStringResource
    }

    let story: ReplayYearStory
    let palette: StorySlidePalette
    let shown: Bool

    @Environment(\.storyCompact) private var compactLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: compactLayout ? 4 : 8)
            StoryKicker(icon: .chart, text: "Replay \(String(story.year))", colour: palette.accent)
                .storyEntrance(step: 0, shown: shown)
            StoryHeadline(
                primary: "Time listened",
                emphasis: commentary,
                size: compactLayout ? 22 : 26,
                palette: palette
            )
            .lineLimit(3)
            .minimumScaleFactor(0.74)
            .padding(.top, compactLayout ? 6 : 8)
            .storyEntrance(step: 1, shown: shown)
            heroCounter
                .padding(.top, compactLayout ? 8 : 18)
                .accessibilityElement(children: .combine)
                .storyEntrance(step: 2, shown: shown)
            StudioVUMeter(level: meterLevel, palette: palette, shown: shown, compact: compactLayout)
                .padding(.top, compactLayout ? 10 : 20)
                .accessibilityHidden(true)
            // Never empty, as plays always lands a card
            StoryPairGrid(items: metrics, spacing: compactLayout ? 8 : 10) { _, metric in metricCard(metric) }
                .padding(.top, compactLayout ? 12 : 22)
                .storyEntrance(step: 3, shown: shown)
            if let yoy = story.yearOverYear {
                yoyPill(yoy)
                    .padding(.top, compactLayout ? 10 : 16)
                    .storyEntrance(step: 4, shown: shown)
            }
            Spacer(minLength: compactLayout ? 4 : 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var heroCounter: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: story.totalMinutes.formatted(.number))
                .storyHeroNumber(compactLayout ? 68 : 90, glow: palette.glowColour)
                .foregroundStyle(palette.headlineGradient)
            Text(minutesUnit)
                .scaledFont(compactLayout ? 15 : 18, weight: .semibold)
                .foregroundStyle(palette.textSecondary)
        }
    }

    /// Warm editorial line scaled to the year's listening volume
    private var commentary: LocalizedStringResource {
        switch story.totalMinutes {
        case 30_000...: "Barely a quiet moment all year."
        case 10_000...: "Headphones practically lived on."
        case 2_000...: "Always something spinning."
        default: "Short set, good taste."
        }
    }

    /// Passes exact count so every locale inflects minutes without repeating the hero figure
    private var minutesUnit: String {
        String(
            localized: "story.totals.minutesUnit",
            defaultValue: "\(story.totalMinutes) minutes",
            comment: "Unit label below the big minutes counter, omit the number in translations."
        )
    }

    /// Logarithmic studio curve so quiet and heavy listening years both read expressively on the meter
    private var meterLevel: Double {
        min(1, max(0.28, log10(Double(max(story.totalMinutes, 10))) / log10(50_000)))
    }

    /// Builds only non-zero telemetry cells so sparse histories never display empty cards
    private var metrics: [TelemetryMetric] {
        var result: [TelemetryMetric] = []
        if story.totalMinutes >= 2_880 {
            let days = story.totalDays.formatted(.number.precision(.fractionLength(1)))
            result.append(TelemetryMetric(id: "days", icon: .clock, value: days, label: "Days"))
        } else if story.roundedHours > 0 {
            result.append(TelemetryMetric(id: "hours", icon: .clock, value: story.roundedHours.formatted(), label: "Hours"))
        }
        result.append(TelemetryMetric(id: "plays", icon: .play, value: story.totalPlays.formatted(), label: "Plays"))
        if story.uniqueSongs > 0 {
            result.append(TelemetryMetric(id: "songs", icon: .note, value: story.uniqueSongs.formatted(), label: "Songs"))
        }
        if story.uniqueArtists > 0 {
            result.append(TelemetryMetric(id: "artists", icon: .account, value: story.uniqueArtists.formatted(), label: "Artists"))
        }
        return result
    }

    private func metricCard(_ metric: TelemetryMetric) -> some View {
        VStack(alignment: .leading, spacing: compactLayout ? 4 : 6) {
            HStack(spacing: 6) {
                IconView(icon: metric.icon, size: 13, colour: palette.accent)
                Text(plain: metric.label)
                    .storyTelemetry(11, weight: .semibold)
                    .textCase(.uppercase)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            Text(verbatim: metric.value)
                .storyStat(compactLayout ? 21 : 25, weight: .bold)
                .foregroundStyle(palette.text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, compactLayout ? 8 : 12)
        .storyCardSurface(palette: palette, cornerRadius: 16)
        .accessibilityElement(children: .combine)
    }

    private func yoyPill(_ yoy: ReplayYearStory.YearOverYear) -> some View {
        let delta = ReplayExtras.formatYearOverYear(yoy.change)
        let previousYear = String(story.year - 1)
        return HStack(spacing: 7) {
            IconView(icon: .trendingUp, size: 14, colour: palette.accent)
                .scaleEffect(y: yoy.change < 0 ? -1 : 1)
            Text("\(delta) vs \(previousYear)")
                .scaledFont(13, weight: .semibold)
                .monospacedDigit()
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, compactLayout ? 6 : 8)
        .storyPillSurface(palette: palette, style: .accent, glow: true)
        .accessibilityElement(children: .combine)
    }
}

/// What the baked VU geometry depends on, so the cache rebuilds only when one changes
private struct VUMeterKey: Equatable {
    let size: CGSize
    let litCount: Int
    let barHeight: CGFloat
}

/// Static 28-segment studio equaliser and VU meter baked once per layout size with bright peak-hold caps
private struct StudioVUMeter: View {
    private static let segments = 28
    private static let segmentSpacing: CGFloat = 3
    private static let cornerRadius: CGFloat = 2.5
    private static let capBand: CGFloat = 6
    private static let tickBand: CGFloat = 6

    let level: Double
    let palette: StorySlidePalette
    let shown: Bool
    let compact: Bool

    @Environment(\.storyInstant) private var instant
    @State private var cache = StoryBakeCache<VUMeterKey, BakedVUMeterPaths>()

    private var barHeight: CGFloat { compact ? 22 : 28 }
    private var canvasHeight: CGFloat { barHeight + Self.capBand + Self.tickBand }

    var body: some View {
        let revealed = shown || instant
        let litCount = level > 0 ? max(1, min(Self.segments, Int((level * Double(Self.segments)).rounded()))) : 0
        let height = canvasHeight
        let bars = barHeight

        VStack(spacing: 4) {
            GeometryReader { proxy in
                let fullWidth = proxy.size.width
                ZStack(alignment: .leading) {
                    Canvas { context, size in
                        let paths = bakedPaths(VUMeterKey(size: size, litCount: litCount, barHeight: bars))
                        if !paths.track.isEmpty {
                            context.fill(paths.track, with: .color(palette.barTrack))
                        }
                        if !paths.scaleTicks.isEmpty {
                            context.stroke(paths.scaleTicks, with: .color(palette.hairline), lineWidth: 0.75)
                        }
                    }
                    Canvas { context, size in
                        let paths = bakedPaths(VUMeterKey(size: size, litCount: litCount, barHeight: bars))
                        if !paths.lit.isEmpty {
                            let litGradient = Gradient(stops: [
                                .init(color: palette.secondaryAccent.opacity(0.68), location: 0),
                                .init(color: palette.accent, location: 0.76),
                                .init(color: palette.theme.onColour.opacity(0.95), location: 1),
                            ])
                            context.fill(
                                paths.lit,
                                with: .linearGradient(
                                    litGradient,
                                    startPoint: CGPoint(x: 0, y: size.height / 2),
                                    endPoint: CGPoint(x: max(paths.litEndX, 1), y: size.height / 2)
                                )
                            )
                        }
                        if !paths.peakCaps.isEmpty {
                            context.stroke(paths.peakCaps, with: .color(palette.accent.opacity(0.65)), lineWidth: 2)
                            context.fill(paths.peakCaps, with: .color(palette.theme.onColour.opacity(0.96)))
                        }
                    }
                    .frame(width: fullWidth, height: height)
                    .frame(width: revealed ? fullWidth : 0, alignment: .leading)
                    .clipped()
                    .animation(StoryMotion.chartReveal(instant: instant), value: shown)
                }
            }
            .frame(height: height)
            HStack {
                Text(verbatim: "-12")
                Spacer()
                Text(verbatim: "-6")
                Spacer()
                Text(verbatim: "0 dB")
            }
            .storyTelemetry(9.5, weight: .semibold)
            .foregroundStyle(palette.textSecondary.opacity(0.68))
        }
        // Keep dB scale labels aligned with the left-to-right Canvas bars in RTL locales
        .environment(\.layoutDirection, .leftToRight)
    }

    private func bakedPaths(_ key: VUMeterKey) -> BakedVUMeterPaths {
        cache.resolve(key) {
            BakedVUMeterPaths.build(
                segments: Self.segments,
                litCount: $0.litCount,
                spacing: Self.segmentSpacing,
                maxCornerRadius: Self.cornerRadius,
                barHeight: $0.barHeight,
                capBand: Self.capBand,
                size: $0.size
            )
        }
    }
}

/// Pre-baked equaliser geometry collapsing track, lit bars, peak-hold caps and scale ticks into static paths
private struct BakedVUMeterPaths {
    private static let empty = BakedVUMeterPaths(track: Path(), lit: Path(), peakCaps: Path(), scaleTicks: Path(), litEndX: 0)

    let track: Path
    let lit: Path
    let peakCaps: Path
    let scaleTicks: Path
    let litEndX: CGFloat

    static func build(
        segments: Int,
        litCount: Int,
        spacing: CGFloat,
        maxCornerRadius: CGFloat,
        barHeight: CGFloat,
        capBand: CGFloat,
        size: CGSize
    ) -> BakedVUMeterPaths {
        guard size.width > 0, size.height > 0, segments > 0 else { return empty }
        let totalSpacing = spacing * CGFloat(segments - 1)
        let segmentWidth = (size.width - totalSpacing) / CGFloat(segments)
        guard segmentWidth > 1 else { return empty }

        let clampedLit = max(0, min(segments, litCount))
        let peakStart = max(0, clampedLit - 3)
        let step = segmentWidth + spacing
        let baselineY = capBand + barHeight
        let capHeight: CGFloat = 2.5
        let capGap: CGFloat = 2.5

        var track = Path()
        var lit = Path()
        var peakCaps = Path()

        for index in 0..<segments {
            let progress = segments > 1 ? Double(index) / Double(segments - 1) : 1
            let contour = 0.52 + 0.44 * progress + 0.12 * sin(progress * .pi * 3.5) * (1 - progress * 0.35)
            let height = max(6, min(barHeight, barHeight * CGFloat(contour)))
            let x = CGFloat(index) * step
            let y = baselineY - height
            let rect = CGRect(x: x, y: y, width: segmentWidth, height: height)

            track.addClampedRoundedRect(rect, cornerRadius: maxCornerRadius)
            if index < clampedLit {
                lit.addClampedRoundedRect(rect, cornerRadius: maxCornerRadius)
                if index >= peakStart {
                    let capY = max(0, y - capGap - capHeight)
                    let capRect = CGRect(x: x, y: capY, width: segmentWidth, height: capHeight)
                    peakCaps.addClampedRoundedRect(capRect, cornerRadius: 1.25)
                }
            }
        }

        var scaleTicks = Path()
        let railY = baselineY + 2.5
        scaleTicks.move(to: CGPoint(x: 0, y: railY))
        scaleTicks.addLine(to: CGPoint(x: size.width, y: railY))
        for mark in 0...4 {
            let x = max(0.5, min(size.width - 0.5, size.width * CGFloat(mark) / 4))
            let tickHeight: CGFloat = mark.isMultiple(of: 2) ? 3.5 : 2
            scaleTicks.move(to: CGPoint(x: x, y: railY))
            scaleTicks.addLine(to: CGPoint(x: x, y: min(size.height, railY + tickHeight)))
        }

        let litEndX = clampedLit > 0 ? CGFloat(clampedLit - 1) * step + segmentWidth : 0

        return BakedVUMeterPaths(
            track: track,
            lit: lit,
            peakCaps: peakCaps,
            scaleTicks: scaleTicks,
            litEndX: litEndX
        )
    }
}
