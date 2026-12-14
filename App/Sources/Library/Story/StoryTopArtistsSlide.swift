import SwiftUI
import YTMCore

/// Burnished gold festival stage bill with a spotlighted headliner and frosted two by two supporting lineup
struct StoryTopArtistsSlide: View {
    private static let heroPortrait: CGFloat = 130
    private static let compactHeroPortrait: CGFloat = 96
    private static let innerRing: CGFloat = 142
    private static let compactInnerRing: CGFloat = 108
    private static let outerOrbit: CGFloat = 158
    private static let compactOuterOrbit: CGFloat = 122
    private static let resonanceRing: CGFloat = 174
    private static let compactResonanceRing: CGFloat = 134
    private static let supportPortrait: CGFloat = 36

    let artists: [ReplayYearStory.RankedArtist]
    let palette: StorySlidePalette
    let shown: Bool

    @Environment(\.storyCompact) private var compactLayout

    private var heroPortraitSize: CGFloat { compactLayout ? Self.compactHeroPortrait : Self.heroPortrait }
    private var innerRingSize: CGFloat { compactLayout ? Self.compactInnerRing : Self.innerRing }
    private var outerOrbitSize: CGFloat { compactLayout ? Self.compactOuterOrbit : Self.outerOrbit }
    private var resonanceRingSize: CGFloat { compactLayout ? Self.compactResonanceRing : Self.resonanceRing }

    var body: some View {
        let hero = artists.first
        let supporting = Array(artists.dropFirst().prefix(4))

        VStack(alignment: .center, spacing: 0) {
            Spacer(minLength: 8)

            StorySlideTitle(icon: .sparkle, kicker: "Headliners", title: "Top artists", palette: palette, centred: true)
                .storyEntrance(step: 0, shown: shown)

            if let hero {
                headlinerStage(hero)
                    .padding(.top, compactLayout ? 6 : 12)
                    .storyEntrance(step: 1, shown: shown)
            }

            if !supporting.isEmpty {
                StoryPairGrid(items: supporting, spacing: compactLayout ? 8 : 10) { index, artist in
                    supportingTile(artist, rank: index + 2)
                        .storyEntrance(step: index + 2, shown: shown)
                }
                .padding(.top, compactLayout ? 10 : 16)
            }

            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity)
    }

    private func headlinerStage(_ artist: ReplayYearStory.RankedArtist) -> some View {
        VStack(alignment: .center, spacing: compactLayout ? 6 : 10) {
            ZStack {
                // Faint outer resonance ring frames the stage aura without adding export height
                Circle()
                    .strokeBorder(palette.accent.opacity(0.20), lineWidth: 0.75)
                    .frame(width: resonanceRingSize, height: resonanceRingSize)

                Circle()
                    .stroke(
                        palette.secondaryAccent.opacity(0.48),
                        style: StrokeStyle(lineWidth: 1, dash: [3, 5])
                    )
                    .frame(width: outerOrbitSize, height: outerOrbitSize)

                Circle()
                    .strokeBorder(palette.accentGradient, lineWidth: 2)
                    .frame(width: innerRingSize, height: innerRingSize)

                StoryArtworkSlot(
                    url: artist.thumbnail,
                    title: artist.name,
                    size: heroPortraitSize,
                    circular: true,
                    tier: ImagePipeline.cardEdge
                )
            }
            .background {
                StoryRadialGlow(
                    color: palette.glowColour,
                    radius: resonanceRingSize * 0.72,
                    opacity: 0.42,
                    secondary: palette.secondaryAccent,
                    startRadius: heroPortraitSize * 0.25
                )
            }
            .overlay(alignment: .bottom) {
                StoryRankBadge(rank: 1, palette: palette, size: compactLayout ? 22 : 24, icon: .sparkle)
                    .offset(y: -1)
            }

            Text(artist.name)
                .scaledFont(compactLayout ? 24 : 28, weight: .heavy)
                .tracking(-0.4)
                .foregroundStyle(palette.text)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.70)
                .shadow(color: palette.theme.shadowSoft, radius: 10, y: 2)

            StoryFormatting.playsAndMinutes(plays: artist.plays, minutes: artist.minutes, palette: palette)
                .scaledFont(13, weight: .semibold)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 13)
                .padding(.vertical, compactLayout ? 4.5 : 5.5)
                .storyPillSurface(palette: palette, style: .accent)
        }
        .accessibilityElement(children: .combine)
    }

    private func supportingTile(_ artist: ReplayYearStory.RankedArtist, rank: Int) -> some View {
        HStack(alignment: .center, spacing: 8) {
            StoryArtworkSlot(
                url: artist.thumbnail,
                title: artist.name,
                size: Self.supportPortrait,
                circular: true,
                tier: ImagePipeline.smallEdge,
                shadow: false,
                borderColour: palette.accent.opacity(0.68),
                borderWidth: 1
            )

            VStack(alignment: .leading, spacing: 2.5) {
                Text(verbatim: StoryFormatting.rank(rank))
                    .storyTelemetry(10, weight: .bold)
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .storyPillSurface(palette: palette, style: .tinted)
                    .storyRankAccessibility(rank)

                Text(artist.name)
                    .scaledFont(14, weight: .semibold)
                    .foregroundStyle(palette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)

                Text(verbatim: Formatting.plays(artist.plays))
                    .scaledFont(12, weight: .medium)
                    .monospacedDigit()
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, compactLayout ? 7 : 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .storyCardSurface(palette: palette, cornerRadius: 14)
        .accessibilityElement(children: .combine)
    }
}
