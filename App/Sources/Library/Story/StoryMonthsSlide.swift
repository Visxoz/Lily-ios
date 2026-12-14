import SwiftUI
import YTMCore

/// Busiest month slide with an aurora spectrum, floating monthly sleeves and coloured chapter bands
struct StoryMonthsSlide: View {
    private static let standardWaveformHeight: CGFloat = 174
    private static let compactWaveformHeight: CGFloat = 144
    private static let columnSpacing: CGFloat = 3
    private static let letterHeight: CGFloat = 18
    private static let badgeCoverSize: CGFloat = 42

    let story: ReplayYearStory
    let palette: StorySlidePalette
    let shown: Bool

    @Environment(\.storyInstant) private var instant
    @Environment(\.storyCompact) private var isCompact
    /// Bakes paths lazily inside layout so Frame 0 stays synchronous without redraw churn
    @State private var waveformCache = StoryBakeCache<MonthsWaveformKey, MonthsWaveformGeometry>()

    private var settled: Bool { shown || instant }
    private var waveformHeight: CGFloat { isCompact ? Self.compactWaveformHeight : Self.standardWaveformHeight }

    var body: some View {
        // The slide is only offered when there is a busiest month
        let bestIndex = story.busiestMonthIndex ?? 0
        let bestName = story.monthWideNames.indices.contains(bestIndex) ? story.monthWideNames[bestIndex] : ""
        let bestMonth = story.months.indices.contains(bestIndex) ? story.months[bestIndex] : nil
        let bestMinutes = bestMonth?.minutes ?? 0

        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 8)
            topHeader(bestName: bestName, bestMinutes: bestMinutes, topTrack: bestMonth?.topTrack)
                .storyEntrance(step: 0, shown: shown)
            spectrumCard(bestIndex: bestIndex)
                .padding(.top, isCompact ? 12 : 18)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(monthsSummary)
            if !story.eras.isEmpty {
                chaptersGrid
                    .padding(.top, isCompact ? 10 : 14)
                    .storyEntrance(step: 2, shown: shown)
            }
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func topHeader(bestName: String, bestMinutes: Int, topTrack: ReplayYearStory.RankedTrack?) -> some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                StoryKicker(icon: .chart, text: "Month by month", colour: palette.textSecondary)
                Text(verbatim: bestName)
                    .pageTitle(isCompact ? 36 : 42)
                    .foregroundStyle(palette.accentGradient)
                    .shadow(color: palette.glowColour.opacity(0.32), radius: 14, y: 3)
                    .lineLimit(1).minimumScaleFactor(0.55)
                    .accessibilityAddTraits(.isHeader)
                Text("Peak month · \(StoryFormatting.minutes(bestMinutes))")
                    .scaledFont(15, weight: .semibold).monospacedDigit()
                    .foregroundStyle(palette.text)
                    .lineLimit(1).minimumScaleFactor(0.62)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            .accessibilityElement(children: .combine)
            if let topTrack { peakTrackBadge(topTrack) }
        }
    }

    private func peakTrackBadge(_ topTrack: ReplayYearStory.RankedTrack) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Small tier fits forty-two point badges cleanly and matches the monthly arc single-tier plan
            StoryArtworkSlot(
                url: topTrack.thumbnail, title: topTrack.track.title, size: Self.badgeCoverSize,
                cornerRadius: 9, tier: ImagePipeline.smallEdge, shadow: false, glow: palette.glowColour
            )
            Text(verbatim: topTrack.track.title)
                .scaledFont(11, weight: .semibold).foregroundStyle(palette.text)
                .lineLimit(2).multilineTextAlignment(.leading)
        }
        .frame(width: 96, alignment: .leading)
        .padding(9)
        .storyCardSurface(palette: palette, cornerRadius: 14, accentRim: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Top song, \(topTrack.track.title)"))
    }

    private func spectrumCard(bestIndex: Int) -> some View {
        let peak = CGFloat(max(story.months.map(\.minutes).max() ?? 0, 1))
        let ratios: [CGFloat] = (0..<12).map { index in
            let minutes = story.months.indices.contains(index) ? story.months[index].minutes : 0
            return minutes > 0 ? CGFloat(minutes) / peak : 0
        }
        let active: [Bool] = (0..<12).map { index in
            story.months.indices.contains(index) && story.months[index].minutes > 0
        }

        return VStack(spacing: 7) {
            waveformStage(bestIndex: bestIndex, ratios: ratios, active: active)
            monthLetterRail(bestIndex: bestIndex, active: active)
            if !story.eras.isEmpty { eraTimelineBar.padding(.top, 1) }
        }
        // Keep the monthly chart left to right so labels and era spans never mirror against Canvas bars
        .environment(\.layoutDirection, .leftToRight)
        .padding(.horizontal, 10).padding(.vertical, isCompact ? 10 : 12)
        .storyCardSurface(palette: palette, cornerRadius: 20)
    }

    private func waveformStage(bestIndex: Int, ratios: [CGFloat], active: [Bool]) -> some View {
        let barsAnimation: Animation? = instant ? nil : .spring(duration: 0.65, bounce: 0.12)
        let coversAnimation: Animation? = instant ? nil : .spring(duration: 0.55, bounce: 0.16).delay(0.14)
        let playheadAnimation: Animation? = instant ? nil : .easeOut(duration: 0.35).delay(0.22)

        return GeometryReader { proxy in
            let key = MonthsWaveformKey(size: proxy.size, ratios: ratios, active: active, bestIndex: bestIndex)
            let geometry = waveformCache.resolve(key) { MonthsWaveformGeometry($0, columnSpacing: Self.columnSpacing) }
            let (barStart, barEnd, reflectEnd) = (CGPoint(x: 0, y: geometry.topCrestY), CGPoint(x: 0, y: geometry.baselineY), CGPoint(x: 0, y: proxy.size.height))
            let barGradient = Gradient(colors: [palette.accent.opacity(0.84), palette.secondaryAccent.opacity(0.32)])
            let peakGradient = Gradient(colors: [StorySlidePalette.darkInk.opacity(0.92), palette.accent, palette.secondaryAccent])
            let reflectGradient = Gradient(colors: [palette.accent.opacity(0.24), palette.secondaryAccent.opacity(0.02)])
            let peakReflect = Gradient(colors: [palette.glowColour.opacity(0.36), palette.glowColour.opacity(0.02)])

            ZStack {
                Canvas { context, _ in
                    context.stroke(geometry.guideLines, with: .color(palette.hairline.opacity(0.55)), lineWidth: 0.5)
                    context.stroke(geometry.baseline, with: .color(palette.hairline), lineWidth: 0.75)
                    context.fill(geometry.quietTicks, with: .color(palette.barTrack.opacity(0.75)))
                }
                // Pre-baked spectrum paths scale purely on the GPU from the studio baseline
                Canvas { context, _ in
                    context.fill(geometry.activeReflections, with: .linearGradient(reflectGradient, startPoint: barEnd, endPoint: reflectEnd))
                    context.fill(geometry.peakReflection, with: .linearGradient(peakReflect, startPoint: barEnd, endPoint: reflectEnd))
                    context.fill(geometry.activeBars, with: .linearGradient(barGradient, startPoint: barStart, endPoint: barEnd))
                    context.fill(geometry.peakGlow, with: .color(palette.glowColour.opacity(0.28)))
                    context.fill(geometry.peakBar, with: .linearGradient(peakGradient, startPoint: barStart, endPoint: barEnd))
                }
                .scaleEffect(y: settled ? 1 : 0.05, anchor: UnitPoint(x: 0.5, y: geometry.baselineFraction))
                .opacity(settled ? 1 : 0)
                .animation(barsAnimation, value: shown)

                Canvas { context, _ in
                    context.stroke(geometry.playheadLine, with: .color(palette.accent.opacity(0.72)), lineWidth: 1)
                    context.fill(geometry.playheadDots, with: .color(palette.accent))
                }
                .scaleEffect(y: settled ? 1 : 0.72, anchor: UnitPoint(x: 0.5, y: geometry.baselineFraction))
                .opacity(settled ? 1 : 0)
                .animation(playheadAnimation, value: shown)

                monthCrestCovers(geometry: geometry, bestIndex: bestIndex, active: active)
                    .opacity(settled ? 1 : 0)
                    .offset(y: settled ? 0 : 8)
                    .animation(coversAnimation, value: shown)
            }
        }
        .frame(height: waveformHeight)
    }

    private func monthCrestCovers(geometry: MonthsWaveformGeometry, bestIndex: Int, active: [Bool]) -> some View {
        ZStack {
            ForEach(0..<12, id: \.self) { index in
                if active[index], story.months.indices.contains(index), let topTrack = story.months[index].topTrack,
                    geometry.columnCentres.indices.contains(index), geometry.coverCentresY.indices.contains(index)
                {
                    let isPeak = index == bestIndex
                    let size = isPeak ? geometry.peakCoverSize : geometry.miniCoverSize
                    StoryArtworkSlot(
                        url: topTrack.thumbnail, title: topTrack.track.title, size: size, cornerRadius: isPeak ? 7 : 5,
                        tier: ImagePipeline.smallEdge, shadow: false, glow: isPeak ? palette.glowColour : nil,
                        borderColour: isPeak ? palette.accent : palette.hairline, borderWidth: isPeak ? 1.5 : 0.6
                    )
                    .position(x: geometry.columnCentres[index], y: geometry.coverCentresY[index])
                    .zIndex(isPeak ? 3 : Double(index % 2 + 1))
                }
            }
        }
    }

    private func monthLetterRail(bestIndex: Int, active: [Bool]) -> some View {
        HStack(spacing: Self.columnSpacing) {
            ForEach(0..<12, id: \.self) { index in
                let letter = story.monthNarrowNames.indices.contains(index) ? story.monthNarrowNames[index] : ""
                let isPeak = index == bestIndex && active[index]
                let colour = isPeak ? palette.accent : (active[index] ? palette.textSecondary : palette.textSecondary.opacity(0.42))
                Text(verbatim: letter)
                    .storyTelemetry(11, weight: isPeak ? .bold : .semibold).foregroundStyle(colour)
                    .lineLimit(1).minimumScaleFactor(0.62)
                    .frame(minWidth: 0, maxWidth: .infinity)
            }
        }
        .frame(minHeight: Self.letterHeight)
    }

    /// Coloured era span bars aligned directly beneath their exact month columns
    private var eraTimelineBar: some View {
        GeometryReader { proxy in
            let colWidth = max(0, (proxy.size.width - Self.columnSpacing * 11) / 12)
            ZStack(alignment: .leading) {
                Capsule().fill(palette.barTrack.opacity(0.45)).frame(height: 5)
                ForEach(story.eras) { era in
                    let start = min(max(era.startMonth - 1, 0), 11)
                    let end = min(max(era.endMonth - 1, start), 11)
                    let spanWidth = max(6, CGFloat(end - start + 1) * colWidth + CGFloat(end - start) * Self.columnSpacing)
                    Capsule().fill(palette.chapterTint(index: era.id))
                        .frame(width: spanWidth, height: 5)
                        .offset(x: CGFloat(start) * (colWidth + Self.columnSpacing))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: 6)
    }

    /// Eras arrive already ordered by start month from YTMCore so we lay out at most two static rows
    private var chaptersGrid: some View {
        StoryPairGrid(items: Array(story.eras.prefix(4)), spacing: 8) { _, era in chapterPill(era) }
    }

    /// Spoken month-by-month minutes standing in for the visual spectrum
    private var monthsSummary: String {
        story.months.indices.compactMap { index in
            let minutes = story.months[index].minutes
            guard minutes > 0, story.monthWideNames.indices.contains(index) else { return nil }
            return [story.monthWideNames[index], StoryFormatting.minutes(minutes)].joined(separator: " ")
        }
        .joined(separator: ", ")
    }

    private func chapterPill(_ era: ReplayYearStory.ListeningEra) -> some View {
        let tint = palette.chapterTint(index: era.id)
        return HStack(spacing: 8) {
            StoryGlowDot(tint: tint, dot: 8, glowRadius: 7, glowOpacity: 0.45)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: chapterSpan(era)).storyTelemetry(10, weight: .bold).foregroundStyle(tint).lineLimit(1).minimumScaleFactor(0.62)
                Text(verbatim: chapterTitle(era)).scaledFont(12, weight: .semibold).foregroundStyle(palette.text).lineLimit(1).minimumScaleFactor(0.62)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10).padding(.vertical, isCompact ? 7 : 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .storyCardSurface(palette: palette, cornerRadius: 12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(chapterAccessibilityLabel(for: era))
    }

    private func chapterSpan(_ era: ReplayYearStory.ListeningEra) -> String {
        let start = shortMonth(era.startMonth)
        let end = shortMonth(era.endMonth)
        return era.startMonth == era.endMonth || end.isEmpty ? start : "\(start)–\(end)"
    }

    private func shortMonth(_ month: Int) -> String {
        let index = month - 1
        guard story.monthShortNames.indices.contains(index) else { return "" }
        return story.monthShortNames[index].localizedUppercase
    }

    private func chapterTitle(_ era: ReplayYearStory.ListeningEra) -> String {
        switch era.kind {
        case .artist(let name): name
        case .peakSeason: String(localized: "Peak season")
        case .heavyRotation: String(localized: "Heavy rotation")
        case .exploration: String(localized: "Exploration")
        case .chillPhase: String(localized: "Chill phase")
        }
    }

    /// Reads wide month names alongside the chapter title for crisp VoiceOver phrasing
    private func chapterAccessibilityLabel(for era: ReplayYearStory.ListeningEra) -> String {
        let title = chapterTitle(era)
        let startIndex = era.startMonth - 1
        let endIndex = era.endMonth - 1
        let startName = story.monthWideNames.indices.contains(startIndex) ? story.monthWideNames[startIndex] : ""
        let endName = story.monthWideNames.indices.contains(endIndex) ? story.monthWideNames[endIndex] : ""
        if startIndex == endIndex || endName.isEmpty {
            return startName.isEmpty ? title : String(localized: "\(title), \(startName)")
        }
        return String(localized: "\(title), \(startName) to \(endName)")
    }
}

/// What the baked spectrum depends on, so the cache rebuilds only when one changes
private struct MonthsWaveformKey: Equatable {
    let size: CGSize
    let ratios: [CGFloat]
    let active: [Bool]
    let bestIndex: Int
}

/// Static pre-baked spectrum paths and floating cover anchor coordinates built once per size
private struct MonthsWaveformGeometry {
    let baselineY: CGFloat
    let baselineFraction: CGFloat
    let topCrestY: CGFloat
    let miniCoverSize: CGFloat
    let peakCoverSize: CGFloat
    let columnCentres: [CGFloat]
    let coverCentresY: [CGFloat]
    let guideLines, baseline, quietTicks, activeBars, activeReflections: Path
    let peakBar, peakReflection, peakGlow, playheadLine, playheadDots: Path

    init(_ key: MonthsWaveformKey, columnSpacing: CGFloat) {
        let (size, ratios, active, bestIndex) = (key.size, key.ratios, key.active, key.bestIndex)
        var (guideLines, baseline, quietTicks, activeBars, activeReflections) = (Path(), Path(), Path(), Path(), Path())
        var (peakBar, peakReflection, peakGlow, playheadLine, playheadDots) = (Path(), Path(), Path(), Path(), Path())
        var (baselineY, baselineFraction, topCrestY): (CGFloat, CGFloat, CGFloat) = (0, 0.85, 0)
        var (miniCover, peakCover): (CGFloat, CGFloat) = (22, 26)
        var (centres, coversY): ([CGFloat], [CGFloat]) = ([], [])

        if size.width > 0, size.height > 0 {
            let colWidth = max(0, (size.width - columnSpacing * 11) / 12)
            miniCover = min(24, max(20, floor(colWidth)))
            peakCover = min(26, miniCover + 4)
            let reflectRoom: CGFloat = 18
            baselineY = max(peakCover + 24, size.height - reflectRoom)
            baselineFraction = baselineY / size.height
            let maxBarHeight = max(baselineY - (peakCover + 8), 24)
            topCrestY = baselineY - maxBarHeight
            let barWidth = min(13, max(6, colWidth * 0.56))
            let tickWidth = max(3, barWidth * 0.48)
            let tickHeight: CGFloat = 4

            baseline.move(to: CGPoint(x: 0, y: baselineY))
            baseline.addLine(to: CGPoint(x: size.width, y: baselineY))
            for step in [0.33, 0.67, 1.0] {
                let y = baselineY - maxBarHeight * step
                guideLines.move(to: CGPoint(x: 0, y: y))
                guideLines.addLine(to: CGPoint(x: size.width, y: y))
            }
            centres.reserveCapacity(12)
            coversY.reserveCapacity(12)

            for index in 0..<12 {
                let centreX = CGFloat(index) * (colWidth + columnSpacing) + colWidth / 2
                let isActive = active.indices.contains(index) && active[index]
                let ratio = ratios.indices.contains(index) ? min(max(ratios[index], 0), 1) : 0
                centres.append(centreX)
                guard isActive else {
                    coversY.append(baselineY - miniCover / 2 - 6)
                    let tickRect = CGRect(x: centreX - tickWidth / 2, y: baselineY - tickHeight / 2, width: tickWidth, height: tickHeight)
                    quietTicks.addClampedRoundedRect(tickRect, cornerRadius: tickHeight / 2)
                    continue
                }
                let barHeight = max(barWidth * 1.4, ratio * maxBarHeight)
                let crestY = baselineY - barHeight
                let barRect = CGRect(x: centreX - barWidth / 2, y: crestY, width: barWidth, height: barHeight)
                let reflectHeight = min(reflectRoom - 2, max(4, barHeight * 0.18))
                let reflectRect = CGRect(x: centreX - barWidth / 2, y: baselineY + 2, width: barWidth, height: reflectHeight)
                let coverSize = index == bestIndex ? peakCover : miniCover
                let coverCentreY = max(coverSize / 2 + 2, crestY - coverSize / 2 - 5)
                coversY.append(coverCentreY)

                if index == bestIndex {
                    peakBar.addClampedRoundedRect(barRect, cornerRadius: barWidth / 2)
                    peakReflection.addClampedRoundedRect(reflectRect, cornerRadius: barWidth / 2)
                    let glowRect = barRect.insetBy(dx: -3.5, dy: -2)
                    peakGlow.addClampedRoundedRect(glowRect, cornerRadius: glowRect.width / 2)
                    let dotRadius: CGFloat = 2.5
                    let topY = min(crestY, coverCentreY + coverSize / 2 + 1)
                    let bottomY = size.height - dotRadius - 1
                    playheadLine.move(to: CGPoint(x: centreX, y: topY))
                    playheadLine.addLine(to: CGPoint(x: centreX, y: bottomY))
                    playheadDots.addCircle(center: CGPoint(x: centreX, y: baselineY), radius: dotRadius)
                    playheadDots.addCircle(center: CGPoint(x: centreX, y: bottomY), radius: dotRadius)
                } else {
                    activeBars.addClampedRoundedRect(barRect, cornerRadius: barWidth / 2)
                    activeReflections.addClampedRoundedRect(reflectRect, cornerRadius: barWidth / 2)
                }
            }
        }

        (self.baselineY, self.baselineFraction, self.topCrestY, self.miniCoverSize, self.peakCoverSize) = (baselineY, baselineFraction, topCrestY, miniCover, peakCover)
        (self.columnCentres, self.coverCentresY) = (centres, coversY)
        (self.guideLines, self.baseline, self.quietTicks, self.activeBars, self.activeReflections) = (guideLines, baseline, quietTicks, activeBars, activeReflections)
        (self.peakBar, self.peakReflection, self.peakGlow, self.playheadLine, self.playheadDots) = (peakBar, peakReflection, peakGlow, playheadLine, playheadDots)
    }
}
