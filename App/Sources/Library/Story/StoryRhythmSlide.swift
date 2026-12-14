import SwiftUI
import YTMCore

/// Twenty-four hour listening clock styled as a luminous midnight starlight radial dial
struct StoryRhythmSlide: View {
    private static let maxDialDiameter: CGFloat = 236
    private static let compactMaxDialDiameter: CGFloat = 184
    private static let dialContainerHeight: CGFloat = 276
    private static let compactDialContainerHeight: CGFloat = 226
    private static let hubDiameter: CGFloat = 86
    private static let compactHubDiameter: CGFloat = 76

    private struct DaypartEntry: Identifiable {
        let id: ReplayYearStory.ListeningRhythm.Daypart
        let label: LocalizedStringResource
        let share: Double
    }

    let rhythm: ReplayYearStory.ListeningRhythm
    let palette: StorySlidePalette
    let shown: Bool

    @Environment(\.storyInstant) private var instant
    @Environment(\.storyCompact) private var compactLayout
    /// Bakes dial paths lazily inside layout so Frame 0 stays synchronous without redraw churn
    @State private var dialCache = StoryBakeCache<RadialDialKey, RadialDialGeometry>()

    private var settled: Bool { shown || instant }
    private var currentHubDiameter: CGFloat { compactLayout ? Self.compactHubDiameter : Self.hubDiameter }
    private var currentContainerHeight: CGFloat { compactLayout ? Self.compactDialContainerHeight : Self.dialContainerHeight }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 8)
            headerSection.storyEntrance(step: 0, shown: shown)
            radialDial.frame(maxWidth: .infinity).padding(.top, compactLayout ? 10 : 16)
            daypartCards.padding(.top, compactLayout ? 12 : 18).storyEntrance(step: 2, shown: shown)
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: compactLayout ? 5 : 8) {
            StoryKicker(icon: .clock, text: "Listening clock", colour: palette.textSecondary)
            Text(plain: headline)
                .pageTitle(compactLayout ? 30 : 34)
                .foregroundStyle(palette.text)
                .lineLimit(2)
                .minimumScaleFactor(0.65)
                .accessibilityAddTraits(.isHeader)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Listening clock, \(headline), peak at \(ReplayExtras.formatHour(rhythm.peakHour))"))
    }

    private var radialDial: some View {
        let dialAnimation: Animation? = instant ? nil : .spring(duration: 0.65, bounce: 0.14)
        let dominantIndex = Self.daypartIndex(for: rhythm.dominantDaypart)
        let hubRadius = currentHubDiameter / 2

        return GeometryReader { proxy in
            // Cap dial size against both axes so compass labels stay clear across locales
            let dialSize = Self.dialDiameter(for: proxy.size, compact: compactLayout)
            let key = RadialDialKey(diameter: dialSize, hubRadius: hubRadius, hours: rhythm.normalisedHours, peakHour: rhythm.peakHour)
            let geometry = dialCache.resolve(key) { RadialDialGeometry($0) }
            let dialCentre = CGPoint(x: dialSize / 2, y: dialSize / 2)
            let spokeGradient = Gradient(colors: [palette.secondaryAccent, palette.accent])
            let peakGradient = Gradient(colors: [palette.accent, StorySlidePalette.darkInk])

            VStack(spacing: 6) {
                compassLabel(hour: 0)
                HStack(spacing: 6) {
                    compassLabel(hour: 18).frame(maxWidth: .infinity, alignment: .trailing)

                    ZStack {
                        StoryRadialGlow(
                            color: palette.glowColour,
                            radius: dialSize * 0.62,
                            opacity: 0.24,
                            startRadius: currentHubDiameter * 0.35
                        )

                        // Guide rings and colour-coded outer daypart rim arcs stay static
                        Canvas { context, _ in
                            context.stroke(geometry.guideRings, with: .color(palette.hairline.opacity(0.85)), lineWidth: 0.75)
                            context.stroke(geometry.minorTicks, with: .color(palette.hairline.opacity(0.65)), lineWidth: 0.75)
                            context.stroke(geometry.cardinalTicks, with: .color(palette.text.opacity(0.45)), lineWidth: 1.25)
                            for (index, arc) in geometry.daypartArcs.enumerated() {
                                let tint = palette.chapterTint(index: index)
                                let isDominant = index == dominantIndex
                                if isDominant {
                                    context.stroke(arc, with: .color(tint.opacity(0.26)), style: RadialDialGeometry.rimGlowStyle)
                                }
                                context.stroke(
                                    arc,
                                    with: .color(tint.opacity(isDominant ? 0.96 : 0.52)),
                                    style: isDominant ? RadialDialGeometry.dominantRimStyle : RadialDialGeometry.rimArcStyle
                                )
                            }
                        }

                        // Pre-baked radial acoustic spokes bloom once on the GPU
                        Canvas { context, _ in
                            context.stroke(geometry.quietSpokes, with: .color(palette.text.opacity(0.20)), style: RadialDialGeometry.spokeStyle)
                            context.stroke(geometry.midSpokes, with: .color(palette.secondaryAccent.opacity(0.62)), style: RadialDialGeometry.spokeStyle)
                            context.stroke(
                                geometry.strongSpokes,
                                with: .radialGradient(spokeGradient, center: dialCentre, startRadius: geometry.spokeInner, endRadius: geometry.outerRadius),
                                style: RadialDialGeometry.spokeStyle
                            )
                            context.stroke(geometry.peakSpoke, with: .color(palette.glowColour.opacity(0.36)), style: RadialDialGeometry.peakHaloStyle)
                            context.stroke(
                                geometry.peakSpoke,
                                with: .radialGradient(peakGradient, center: dialCentre, startRadius: geometry.spokeInner, endRadius: geometry.outerRadius),
                                style: RadialDialGeometry.peakSpokeStyle
                            )
                            context.fill(geometry.peakBeaconHalo, with: .color(palette.glowColour.opacity(0.38)))
                            context.fill(geometry.peakBeaconCore, with: .color(StorySlidePalette.darkInk))
                        }
                        .scaleEffect(settled ? 1 : 0.72)
                        .opacity(settled ? 1 : 0)
                        .animation(dialAnimation, value: shown)

                        centreHub
                    }
                    .frame(width: dialSize, height: dialSize)

                    compassLabel(hour: 6).frame(maxWidth: .infinity, alignment: .leading)
                }
                compassLabel(hour: 12)
            }
            // Keep the twenty-four hour clock clockwise so six and eighteen never flip against Canvas spokes
            .environment(\.layoutDirection, .leftToRight)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: currentContainerHeight)
        .accessibilityHidden(true)
    }

    private static func dialDiameter(for containerSize: CGSize, compact: Bool) -> CGFloat {
        let cap = compact ? compactMaxDialDiameter : maxDialDiameter
        let floorSize: CGFloat = compact ? 152 : 176
        let verticalMargin: CGFloat = compact ? 56 : 60
        return min(cap, max(floorSize, min(containerSize.width - 100, containerSize.height - verticalMargin)))
    }

    private var centreHub: some View {
        let rimGradient = LinearGradient(colors: [palette.accent.opacity(0.62), palette.theme.onColour.opacity(0.14)], startPoint: .topLeading, endPoint: .bottomTrailing)
        return VStack(spacing: 2) {
            Text(verbatim: ReplayExtras.formatHour(rhythm.peakHour))
                .storyStat(compactLayout ? 21 : 24)
                .foregroundStyle(palette.accentGradient)
            Text("Peak")
                .storyTelemetry(10, weight: .bold)
                .textCase(.uppercase)
                .tracking(0.8)
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.60)
        }
        .padding(.horizontal, 8)
        .frame(width: currentHubDiameter, height: currentHubDiameter)
        .background {
            Circle()
                .fill(RadialGradient(colors: [palette.accent.opacity(0.22), palette.cardSurface], center: .topLeading, startRadius: 4, endRadius: currentHubDiameter))
                .shadow(color: palette.glowColour.opacity(0.22), radius: 12)
        }
        .overlay { Circle().strokeBorder(rimGradient, lineWidth: 1) }
    }

    private func compassLabel(hour: Int) -> some View {
        let isPeak = rhythm.peakHour == hour
        return Text(verbatim: ReplayExtras.formatHour(hour))
            .storyTelemetry(11, weight: isPeak ? .bold : .semibold)
            .foregroundStyle(isPeak ? palette.accent : palette.textSecondary)
            .lineLimit(1)
            .minimumScaleFactor(0.65)
    }

    private var daypartCards: some View {
        let entries = [
            DaypartEntry(id: .lateNight, label: "Late night", share: rhythm.daypartShares.lateNight),
            DaypartEntry(id: .morning, label: "Morning", share: rhythm.daypartShares.morning),
            DaypartEntry(id: .afternoon, label: "Afternoon", share: rhythm.daypartShares.afternoon),
            DaypartEntry(id: .evening, label: "Evening", share: rhythm.daypartShares.evening),
        ]

        return HStack(spacing: 5) {
            ForEach(entries) { entry in
                let isDominant = entry.id == rhythm.dominantDaypart
                let tint = palette.chapterTint(index: Self.daypartIndex(for: entry.id))
                VStack(spacing: 5) {
                    StoryGlowDot(tint: tint, dot: 7, glowRadius: isDominant ? 8 : 5.5, glowOpacity: isDominant ? 0.55 : 0.28)

                    Text(verbatim: StoryFormatting.percent(entry.share))
                        .storyStat(compactLayout ? 16 : 18, weight: .bold)
                        .foregroundStyle(isDominant ? tint : palette.text)
                    Text(plain: entry.label)
                        .scaledFont(11, weight: isDominant ? .bold : .medium)
                        .foregroundStyle(isDominant ? palette.text : palette.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.60)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.vertical, compactLayout ? 8 : 10)
                .padding(.horizontal, 4)
                .storyCardSurface(palette: palette, cornerRadius: 14, accentRim: isDominant)
                .accessibilityElement(children: .combine)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Clockwise quadrant from midnight, matching the rim arcs and chapter tints
    private static func daypartIndex(for daypart: ReplayYearStory.ListeningRhythm.Daypart) -> Int {
        switch daypart {
        case .lateNight: 0
        case .morning: 1
        case .afternoon: 2
        case .evening: 3
        }
    }

    private var headline: LocalizedStringResource {
        switch rhythm.dominantDaypart {
        case .lateNight: "After midnight."
        case .morning: "Morning soundtrack."
        case .afternoon: "Midday groove."
        case .evening: "Evening unwind."
        }
    }
}

/// What the baked dial depends on, so the cache rebuilds only when one changes
private struct RadialDialKey: Equatable {
    let diameter: CGFloat
    let hubRadius: CGFloat
    let hours: [Double]
    let peakHour: Int
}

/// Static pre-baked twenty-four hour radial clock paths so the reveal stays purely on the GPU
private struct RadialDialGeometry {
    static let spokeStyle = StrokeStyle(lineWidth: 3.5, lineCap: .round)
    static let peakSpokeStyle = StrokeStyle(lineWidth: 4.5, lineCap: .round)
    static let peakHaloStyle = StrokeStyle(lineWidth: 11, lineCap: .round)
    static let rimArcStyle = StrokeStyle(lineWidth: 3.0, lineCap: .round)
    static let dominantRimStyle = StrokeStyle(lineWidth: 4.0, lineCap: .round)
    static let rimGlowStyle = StrokeStyle(lineWidth: 9.0, lineCap: .round)

    let spokeInner: CGFloat
    let outerRadius: CGFloat
    let guideRings: Path
    let minorTicks: Path
    let cardinalTicks: Path
    let daypartArcs: [Path]
    let quietSpokes: Path
    let midSpokes: Path
    let strongSpokes: Path
    let peakSpoke: Path
    let peakBeaconHalo: Path
    let peakBeaconCore: Path

    init(_ key: RadialDialKey) {
        let (diameter, hubRadius, hours, peakHour) = (key.diameter, key.hubRadius, key.hours, key.peakHour)
        let centre = CGPoint(x: diameter / 2, y: diameter / 2)
        let rimRadius = max(diameter / 2 - 4, hubRadius + 16)
        let outerRadius = max(rimRadius - 7, hubRadius + 10)
        let spokeInner = hubRadius + 8
        let spokeSpan = max(outerRadius - spokeInner - 4, 12)
        let safePeak = min(max(peakHour, 0), 23)
        self.spokeInner = spokeInner
        self.outerRadius = outerRadius

        var guideRings = Path()
        for fraction in [0.50, 1.0] {
            guideRings.addCircle(center: centre, radius: spokeInner + spokeSpan * fraction)
        }

        // Four colour-coded quadrant rim arcs matching Late night, Morning, Afternoon and Evening
        let arcGap = 0.08
        let daypartArcs: [Path] = (0..<4).map { quadrant in
            let start = Double(quadrant) * (.pi / 2) - .pi / 2 + arcGap
            let end = Double(quadrant + 1) * (.pi / 2) - .pi / 2 - arcGap
            var arc = Path()
            arc.addArc(center: centre, radius: rimRadius, startAngle: .radians(start), endAngle: .radians(end), clockwise: false)
            return arc
        }

        var (minorTicks, cardinalTicks) = (Path(), Path())
        for hour in 0..<24 {
            let angle = Self.angle(for: hour)
            if hour.isMultiple(of: 6) {
                cardinalTicks.move(to: Self.point(centre: centre, radius: outerRadius - 2, angle: angle))
                cardinalTicks.addLine(to: Self.point(centre: centre, radius: rimRadius + 2, angle: angle))
            } else {
                minorTicks.move(to: Self.point(centre: centre, radius: outerRadius - 1, angle: angle))
                minorTicks.addLine(to: Self.point(centre: centre, radius: outerRadius + 2, angle: angle))
            }
        }

        var (quietSpokes, midSpokes, strongSpokes, peakSpoke, peakBeaconHalo, peakBeaconCore) = (Path(), Path(), Path(), Path(), Path(), Path())
        for hour in 0..<24 {
            let intensity = min(max(hour < hours.count ? hours[hour] : 0, 0), 1)
            let angle = Self.angle(for: hour)
            let start = Self.point(centre: centre, radius: spokeInner, angle: angle)
            let end = Self.point(centre: centre, radius: spokeInner + max(6, CGFloat(intensity) * spokeSpan), angle: angle)

            if hour == safePeak {
                peakSpoke.move(to: start)
                peakSpoke.addLine(to: end)
                peakBeaconHalo.addCircle(center: end, radius: 7)
                peakBeaconCore.addCircle(center: end, radius: 3.5)
            } else if intensity >= 0.52 {
                strongSpokes.move(to: start)
                strongSpokes.addLine(to: end)
            } else if intensity >= 0.14 {
                midSpokes.move(to: start)
                midSpokes.addLine(to: end)
            } else {
                quietSpokes.move(to: start)
                quietSpokes.addLine(to: end)
            }
        }

        (self.guideRings, self.minorTicks, self.cardinalTicks, self.daypartArcs) = (guideRings, minorTicks, cardinalTicks, daypartArcs)
        (self.quietSpokes, self.midSpokes, self.strongSpokes, self.peakSpoke, self.peakBeaconHalo, self.peakBeaconCore) = (
            quietSpokes, midSpokes, strongSpokes, peakSpoke, peakBeaconHalo, peakBeaconCore
        )
    }

    /// Maps midnight to the top, six in the morning to the right, noon to the bottom and six in the evening to the left
    private static func angle(for hour: Int) -> Double {
        (Double(hour) / 24.0) * 2 * .pi - .pi / 2
    }

    private static func point(centre: CGPoint, radius: CGFloat, angle: Double) -> CGPoint {
        CGPoint(x: centre.x + CGFloat(cos(angle)) * radius, y: centre.y + CGFloat(sin(angle)) * radius)
    }
}
