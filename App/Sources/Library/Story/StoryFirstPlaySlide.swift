import SwiftUI
import YTMCore

/// Warm Rosewater and Velvet Garnet opening spotlight showcasing the earliest track of the year
struct StoryFirstPlaySlide: View {
    private static let phoneSleeveSize: CGFloat = 204
    private static let compactSleeveSize: CGFloat = 168
    private static let padSleeveSize: CGFloat = 224

    let opening: ReplayYearStory.OpeningTrack
    let monthName: String
    let palette: StorySlidePalette
    let shown: Bool

    @Environment(\.storyInstant) private var instant
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.storyCompact) private var compactLayout

    private var sleeveSize: CGFloat {
        if compactLayout { return Self.compactSleeveSize }
        return Fold.isPad && horizontalSizeClass == .regular ? Self.padSleeveSize : Self.phoneSleeveSize
    }

    var body: some View {
        let settled = shown || instant
        let currentSleeve = sleeveSize
        let sectionGap: CGFloat = compactLayout ? 16 : 28

        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: compactLayout ? 4 : 8)
            specBar
                .storyEntrance(step: 0, shown: shown)
            artworkStage(sleeveSize: currentSleeve, settled: settled)
                .frame(maxWidth: .infinity)
                .padding(.top, sectionGap)
            linerNotesCard
                .padding(.top, sectionGap)
                .storyEntrance(step: 2, shown: shown)
            Spacer(minLength: compactLayout ? 4 : 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var specBar: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                IconView(icon: .album, size: 12, colour: palette.accent)
                Text("First spin")
                    .headerLabel(palette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .storyPillSurface(palette: palette, style: .accent)
            Spacer(minLength: 4)
            if !dateStamp.isEmpty {
                Text(verbatim: dateStamp)
                    .storyTelemetry(11.5, weight: .bold)
                    .foregroundStyle(palette.accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .storyPillSurface(palette: palette, style: .translucent)
                    .accessibilityLabel(dateAccessibilityLabel)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func artworkStage(sleeveSize: CGFloat, settled: Bool) -> some View {
        let sleeveAnimation: Animation? = instant ? nil : .spring(duration: 0.56, bounce: 0.14).delay(0.08)
        return ZStack {
            StoryRadialGlow(
                color: palette.glowColour,
                radius: sleeveSize * 0.78,
                opacity: 0.36,
                secondary: palette.secondaryAccent,
                startRadius: 12
            )
            StoryEchoSleeve(
                size: sleeveSize * 0.94,
                cornerRadius: 16,
                palette: palette,
                offsetX: 14,
                offsetY: 8,
                rotation: 5,
                shown: shown,
                fade: true
            )
            StoryArtworkSlot(
                url: opening.thumbnail,
                title: opening.track.title,
                size: sleeveSize,
                cornerRadius: 16,
                tier: ImagePipeline.cardEdge,
                shadow: true,
                borderColour: palette.accent.opacity(0.32),
                borderWidth: 0.75
            )
            .scaleEffect(settled ? 1 : 0.94)
            .opacity(settled ? 1 : 0)
            .animation(sleeveAnimation, value: shown)
        }
        .frame(height: sleeveSize + 14)
    }

    private var linerNotesCard: some View {
        VStack(alignment: .leading, spacing: compactLayout ? 6 : 8) {
            HStack(spacing: 10) {
                Text(verbatim: StoryFormatting.rank(1))
                    .storyTelemetry(11, weight: .bold)
                    .tracking(1.1)
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)
                StoryHairline(colour: palette.accent.opacity(0.34))
            }
            Text(opening.track.title)
                .scaledFont(compactLayout ? 23 : 26, weight: .bold)
                .tracking(-0.4)
                .foregroundStyle(palette.headlineGradient)
                .lineLimit(2)
                .minimumScaleFactor(0.76)
            if !opening.track.artistNames.isEmpty {
                Text(opening.track.artistNames)
                    .scaledFont(compactLayout ? 15 : 16, weight: .medium)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
            }
            StoryHairline(palette: palette)
                .padding(.top, compactLayout ? 2 : 4)
            HStack(spacing: 7) {
                IconView(icon: .sparkle, size: 13, colour: palette.accent)
                Text(plain: closingNote)
                    .scaledFont(compactLayout ? 14 : 15, weight: .semibold)
                    .foregroundStyle(palette.accent)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .shadow(color: palette.glowColour.opacity(0.42), radius: 10, y: 2)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, compactLayout ? 12 : 16)
        .storyCardSurface(palette: palette, cornerRadius: 20, accentRim: true)
        .accessibilityElement(children: .combine)
    }

    /// Monospaced short date when exact day is known, otherwise the opening month name
    private var dateStamp: String {
        if let date = opening.date, opening.precision != .firstActiveMonthTop {
            return StoryFormatting.shortDate(date)
        }
        return monthName.localizedUppercase
    }

    /// Wide natural-case date for VoiceOver so the stamp reads cleanly instead of all-caps abbreviations
    private var dateAccessibilityLabel: String {
        if let date = opening.date, opening.precision != .firstActiveMonthTop {
            return StoryFormatting.wideDate(date)
        }
        return monthName
    }

    /// Keeps wording truthful when daily history was pruned or legacy logs only hold month totals
    private var closingNote: LocalizedStringResource {
        switch opening.precision {
        case .exactDaySingleTrack: "The very first track you put on."
        case .exactDayTopTrack: "Your most played song on day one."
        case .firstActiveDayMonthTop, .firstActiveMonthTop: "Your soundtrack out of the gate."
        }
    }
}
