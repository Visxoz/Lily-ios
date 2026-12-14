import SwiftUI
import YTMCore

/// Highlights the listener's single biggest day as a notched crimson studio session pass
struct StoryBingeSlide: View {
    private static let sleeveSize: CGFloat = 68
    private static let compactSleeveSize: CGFloat = 56
    private static let passCornerRadius: CGFloat = 22
    private static let notchRadius: CGFloat = 10

    let binge: ReplayYearStory.BingeDay
    let palette: StorySlidePalette
    let shown: Bool

    @Environment(\.storyCompact) private var compactLayout

    private var cardInset: CGFloat { compactLayout ? 18 : 22 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 8)
            headerSection.storyEntrance(step: 0, shown: shown)
            sessionPassCard
                .padding(.top, compactLayout ? 14 : 22)
                .storyEntrance(step: 1, shown: shown)
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: compactLayout ? 6 : 10) {
            HStack(alignment: .center, spacing: 8) {
                StoryKicker(icon: .clock, text: "Longest session", colour: palette.textSecondary)
                Spacer(minLength: 8)
                dateStampPill
            }
            Text("Couldn't hit pause.")
                .pageTitle(compactLayout ? 28 : 32)
                .foregroundStyle(palette.text)
                .lineLimit(2)
                .minimumScaleFactor(0.65)
                .accessibilityAddTraits(.isHeader)
        }
        .accessibilityElement(children: .combine)
    }

    private var dateStampPill: some View {
        Text(verbatim: StoryFormatting.shortDate(binge.date))
            .storyTelemetry(12, weight: .bold)
            .foregroundStyle(palette.accent)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .storyPillSurface(palette: palette, style: .tinted)
            .layoutPriority(1)
            .accessibilityLabel(StoryFormatting.wideDate(binge.date))
    }

    @ViewBuilder
    private var sessionPassCard: some View {
        if let topTrack = binge.topTrack {
            let upperShape = TicketHalfShape(cornerRadius: Self.passCornerRadius, notchRadius: Self.notchRadius, notchedEdge: .bottom)
            let lowerShape = TicketHalfShape(cornerRadius: Self.passCornerRadius, notchRadius: Self.notchRadius, notchedEdge: .top)
            let upperOutline = TicketHalfOutline(cornerRadius: Self.passCornerRadius, notchRadius: Self.notchRadius, notchedEdge: .bottom)
            let lowerOutline = TicketHalfOutline(cornerRadius: Self.passCornerRadius, notchRadius: Self.notchRadius, notchedEdge: .top)

            VStack(alignment: .leading, spacing: 0) {
                passUpperHalf
                    .padding(.horizontal, cardInset)
                    .padding(.top, compactLayout ? 16 : 22)
                    .padding(.bottom, compactLayout ? 18 : 24)
                    .background { upperShape.fill(upperFill) }
                    .overlay { upperOutline.stroke(upperBorderGradient, lineWidth: 0.75) }

                passLowerHalf(topTrack)
                    .padding(.horizontal, cardInset)
                    .padding(.vertical, compactLayout ? 15 : 22)
                    .background { lowerShape.fill(lowerFill) }
                    .overlay { lowerOutline.stroke(lowerBorderGradient, lineWidth: 0.75) }
                    .overlay(alignment: .top) {
                        TicketPerforation(colour: palette.accent.opacity(0.44), inset: Self.notchRadius + 6)
                            .frame(height: 2)
                            .offset(y: -1)
                            .accessibilityHidden(true)
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            passUpperHalf
                .padding(cardInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .storyCardSurface(palette: palette, cornerRadius: Self.passCornerRadius, accentRim: true)
        }
    }

    private var upperFill: LinearGradient {
        LinearGradient(colors: [palette.accent.opacity(0.20), palette.theme.onColour.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var lowerFill: LinearGradient {
        LinearGradient(colors: [palette.theme.onColour.opacity(0.09), palette.secondaryAccent.opacity(0.10)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var upperBorderGradient: LinearGradient {
        LinearGradient(colors: [palette.accent.opacity(0.62), palette.theme.onColour.opacity(0.16)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var lowerBorderGradient: LinearGradient {
        LinearGradient(colors: [palette.theme.onColour.opacity(0.24), palette.accent.opacity(0.18)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var passUpperHalf: some View {
        VStack(alignment: .leading, spacing: compactLayout ? 4 : 6) {
            Text(verbatim: binge.minutes.formatted(.number))
                .storyHeroNumber(compactLayout ? 62 : 76, glow: palette.glowColour)
                .foregroundStyle(palette.accentGradient)

            Text(minutesUnitLabel)
                .scaledFont(compactLayout ? 15 : 17, weight: .semibold)
                .foregroundStyle(palette.text)
                .fixedSize(horizontal: false, vertical: true)

            if hasTelemetryPills {
                // Fall back to a stacked column so longer locale play labels never clip inside narrow passes
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { telemetryPills }
                    VStack(alignment: .leading, spacing: 6) { telemetryPills }
                }
                .padding(.top, compactLayout ? 8 : 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(upperAccessibilityLabel)
    }

    @ViewBuilder
    private var telemetryPills: some View {
        if let hoursLabel { telemetryPill(icon: .clock, text: hoursLabel) }
        if let plays = binge.plays, plays > 0 { telemetryPill(icon: .play, text: Formatting.plays(plays)) }
    }

    private func passLowerHalf(_ topTrack: ReplayYearStory.RankedTrack) -> some View {
        HStack(alignment: .center, spacing: compactLayout ? 12 : 14) {
            StoryArtworkSlot(
                url: topTrack.thumbnail,
                title: topTrack.track.title,
                size: compactLayout ? Self.compactSleeveSize : Self.sleeveSize,
                cornerRadius: 12,
                tier: ImagePipeline.cardEdge,
                shadow: false,
                glow: palette.glowColour
            )

            VStack(alignment: .leading, spacing: 4) {
                if let scopeCaption {
                    Text(plain: scopeCaption)
                        .headerLabel(palette.accent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                }
                Text(verbatim: topTrack.track.title)
                    .scaledFont(compactLayout ? 15 : 17, weight: .bold)
                    .foregroundStyle(palette.text)
                    .lineLimit(2)
                if !topTrack.track.artistNames.isEmpty {
                    Text(verbatim: topTrack.track.artistNames)
                        .scaledFont(compactLayout ? 13 : 14, weight: .medium)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func telemetryPill(icon: Icon, text: String) -> some View {
        HStack(spacing: 5) {
            IconView(icon: icon, size: 11, colour: palette.accent).accessibilityHidden(true)
            Text(verbatim: text)
                .storyTelemetry(12, weight: .semibold)
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.68)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .storyPillSurface(palette: palette, style: .tinted)
    }

    private var hasTelemetryPills: Bool { hoursLabel != nil || (binge.plays ?? 0) > 0 }

    private var hoursLabel: String? {
        guard binge.minutes >= 60 else { return nil }
        return Measurement(value: Double(binge.minutes) / 60, unit: UnitDuration.hours).formatted(
            .measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(1)))
        )
    }

    /// Pass the count so inflected locales can pluralise cleanly beneath the large figure
    private var minutesUnitLabel: String {
        String(
            localized: "story.binge.minutesInOneDay",
            defaultValue: "\(binge.minutes) minutes in one day",
            comment: "Unit label below the minutes counter on the longest session pass, omit the count in translations because the figure sits above"
        )
    }

    private var upperAccessibilityLabel: String {
        var parts = [String(localized: "\(binge.minutes) minutes in one day")]
        if let hoursLabel { parts.append(hoursLabel) }
        if let plays = binge.plays, plays > 0 { parts.append(Formatting.plays(plays)) }
        return parts.joined(separator: ", ")
    }

    /// Keep captions honest when daily detail aged out past a hundred days
    private var scopeCaption: LocalizedStringResource? {
        switch binge.trackScope {
        case .thatDay: "Most played that day"
        case .thatMonth: "Most played that month"
        case .none: nil
        }
    }
}

/// Which edge carries the concave quarter-circle ticket notches
private nonisolated enum TicketNotchedEdge {
    case top
    case bottom
}

/// Closed ticket half shape that meets its twin to form exact semicircular notches on Frame 0
private nonisolated struct TicketHalfShape: Shape {
    let cornerRadius: CGFloat
    let notchRadius: CGFloat
    let notchedEdge: TicketNotchedEdge

    func path(in rect: CGRect) -> Path {
        var path = TicketHalfOutline.outerPath(in: rect, cornerRadius: cornerRadius, notchRadius: notchRadius, notchedEdge: notchedEdge)
        path.closeSubpath()
        return path
    }
}

/// Open outer border path that omits the perforation seam so dashed ticks stay crisp
private nonisolated struct TicketHalfOutline: Shape {
    let cornerRadius: CGFloat
    let notchRadius: CGFloat
    let notchedEdge: TicketNotchedEdge

    func path(in rect: CGRect) -> Path {
        Self.outerPath(in: rect, cornerRadius: cornerRadius, notchRadius: notchRadius, notchedEdge: notchedEdge)
    }

    static func outerPath(in rect: CGRect, cornerRadius: CGFloat, notchRadius: CGFloat, notchedEdge: TicketNotchedEdge) -> Path {
        var path = Path()
        guard rect.width > 0, rect.height > 0 else { return path }
        let radius = max(0, min(cornerRadius, rect.width / 2, rect.height / 2))
        let notch = max(0, min(notchRadius, rect.width / 4, rect.height / 2))

        switch notchedEdge {
        case .bottom:
            path.move(to: CGPoint(x: rect.minX + notch, y: rect.maxY))
            path.addArc(center: CGPoint(x: rect.minX, y: rect.maxY), radius: notch, startAngle: .zero, endAngle: .radians(-.pi / 2), clockwise: true)
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
            path.addArc(center: CGPoint(x: rect.minX + radius, y: rect.minY + radius), radius: radius, startAngle: .radians(.pi), endAngle: .radians(-.pi / 2), clockwise: false)
            path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
            path.addArc(center: CGPoint(x: rect.maxX - radius, y: rect.minY + radius), radius: radius, startAngle: .radians(-.pi / 2), endAngle: .zero, clockwise: false)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - notch))
            path.addArc(center: CGPoint(x: rect.maxX, y: rect.maxY), radius: notch, startAngle: .radians(-.pi / 2), endAngle: .radians(.pi), clockwise: true)
        case .top:
            path.move(to: CGPoint(x: rect.maxX - notch, y: rect.minY))
            path.addArc(center: CGPoint(x: rect.maxX, y: rect.minY), radius: notch, startAngle: .radians(.pi), endAngle: .radians(.pi / 2), clockwise: true)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
            path.addArc(center: CGPoint(x: rect.maxX - radius, y: rect.maxY - radius), radius: radius, startAngle: .zero, endAngle: .radians(.pi / 2), clockwise: false)
            path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
            path.addArc(center: CGPoint(x: rect.minX + radius, y: rect.maxY - radius), radius: radius, startAngle: .radians(.pi / 2), endAngle: .radians(.pi), clockwise: false)
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + notch))
            path.addArc(center: CGPoint(x: rect.minX, y: rect.minY), radius: notch, startAngle: .radians(.pi / 2), endAngle: .zero, clockwise: true)
        }
        return path
    }
}

/// Crisp dashed ticket perforation spanning between the semicircular pass notches
private struct TicketPerforation: View {
    private static let dashStyle = StrokeStyle(lineWidth: 1.25, lineCap: .round, dash: [4, 5])

    let colour: Color
    let inset: CGFloat

    var body: some View {
        Canvas { context, size in
            guard size.width > inset * 2 else { return }
            var path = Path()
            let midY = size.height / 2
            path.move(to: CGPoint(x: inset, y: midY))
            path.addLine(to: CGPoint(x: size.width - inset, y: midY))
            context.stroke(path, with: .color(colour), style: Self.dashStyle)
        }
    }
}
