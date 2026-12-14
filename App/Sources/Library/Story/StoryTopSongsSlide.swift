import SwiftUI
import YTMCore

/// Ultraviolet heavy rotation tracklist pairing an elevated spotlight card with luminous play-share bars
struct StoryTopSongsSlide: View {
    private static let heroArt: CGFloat = 104
    private static let compactHeroArt: CGFloat = 82
    private static let rowArt: CGFloat = 42
    private static let compactRowArt: CGFloat = 34
    private static let barHeight: CGFloat = 3.5
    private static let compactBarHeight: CGFloat = 3

    let tracks: [ReplayYearStory.RankedTrack]
    let palette: StorySlidePalette
    let shown: Bool

    @ScaledMetric(relativeTo: .footnote) private var rankWidth: CGFloat = 22
    @Environment(\.storyInstant) private var instant
    @Environment(\.storyCompact) private var compactLayout
    @Environment(\.layoutDirection) private var layoutDirection

    private var isRTL: Bool { layoutDirection == .rightToLeft }
    private var heroArtSize: CGFloat { compactLayout ? Self.compactHeroArt : Self.heroArt }
    private var rowArtSize: CGFloat { compactLayout ? Self.compactRowArt : Self.rowArt }
    private var shareBarHeight: CGFloat { compactLayout ? Self.compactBarHeight : Self.barHeight }

    var body: some View {
        let hero = tracks.first
        let topPlays = max(hero?.plays ?? 1, 1)
        let runnersUp = Array(tracks.dropFirst().prefix(4))

        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 8)

            StorySlideTitle(icon: .note, kicker: "Heavy rotation", title: "Top songs", palette: palette)
                .storyEntrance(step: 0, shown: shown)

            if let hero {
                spotlightCard(hero)
                    .padding(.top, compactLayout ? 8 : 14)
                    .storyEntrance(step: 1, shown: shown)
            }

            if !runnersUp.isEmpty {
                VStack(alignment: .leading, spacing: compactLayout ? 6 : 8) {
                    ForEach(Array(runnersUp.enumerated()), id: \.element.id) { offset, track in
                        let rank = offset + 2
                        trackRow(track, rank: rank, topPlays: topPlays, rowOffset: offset)
                            .storyEntrance(step: rank, shown: shown)
                    }
                }
                .padding(.top, compactLayout ? 8 : 12)
            }

            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func spotlightCard(_ track: ReplayYearStory.RankedTrack) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: 18, style: .continuous)

        return HStack(alignment: .center, spacing: compactLayout ? 12 : 14) {
            VStack(alignment: .leading, spacing: compactLayout ? 3.5 : 5) {
                StoryRankBadge(rank: 1, palette: palette, size: compactLayout ? 21 : 23)

                Text(track.track.title)
                    .scaledFont(compactLayout ? 19 : 22, weight: .bold)
                    .tracking(-0.3)
                    .foregroundStyle(palette.text)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .padding(.top, compactLayout ? 1 : 2)

                if !track.track.artistNames.isEmpty {
                    Text(track.track.artistNames)
                        .scaledFont(compactLayout ? 13 : 14, weight: .medium)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }

                StoryFormatting.playsAndMinutes(plays: track.plays, minutes: track.minutes, palette: palette)
                    .scaledFont(13, weight: .semibold)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .padding(.top, compactLayout ? 1 : 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Artwork sits on the trailing side so the rank and title read first
            StoryArtworkSlot(
                url: track.thumbnail,
                title: track.track.title,
                size: heroArtSize,
                cornerRadius: 12,
                tier: ImagePipeline.cardEdge,
                glow: palette.glowColour,
                borderColour: palette.accent.opacity(0.48),
                borderWidth: 0.75
            )
        }
        .padding(compactLayout ? 10 : 13)
        .background {
            cardShape
                .fill(
                    RadialGradient(
                        colors: [
                            palette.glowColour.opacity(0.24),
                            palette.secondaryAccent.opacity(0.08),
                            palette.glowColour.opacity(0),
                        ],
                        center: UnitPoint(x: isRTL ? 0.18 : 0.82, y: 0.5),
                        startRadius: 8,
                        endRadius: 150
                    )
                )
        }
        .storyCardSurface(palette: palette, cornerRadius: 18, accentRim: true)
        .accessibilityElement(children: .combine)
    }

    private func trackRow(
        _ track: ReplayYearStory.RankedTrack,
        rank: Int,
        topPlays: Int,
        rowOffset: Int
    ) -> some View {
        let share = max(0.08, min(1, CGFloat(track.plays) / CGFloat(topPlays)))
        let barVisible = instant || shown
        let rowShape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let barStart: UnitPoint = isRTL ? .trailing : .leading
        let barEnd: UnitPoint = isRTL ? .leading : .trailing

        return VStack(alignment: .leading, spacing: compactLayout ? 4.5 : 6.5) {
            HStack(alignment: .center, spacing: 10) {
                Text(verbatim: StoryFormatting.rank(rank))
                    .storyTelemetry(12, weight: .bold)
                    .foregroundStyle(palette.accent.opacity(0.92))
                    .frame(minWidth: rankWidth, alignment: .leading)
                    .storyRankAccessibility(rank)

                StoryArtworkSlot(
                    url: track.thumbnail,
                    title: track.track.title,
                    size: rowArtSize,
                    cornerRadius: 8,
                    tier: ImagePipeline.smallEdge,
                    shadow: false
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.track.title)
                        .scaledFont(compactLayout ? 14 : 15, weight: .semibold)
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                    if !track.track.artistNames.isEmpty {
                        Text(track.track.artistNames)
                            .scaledFont(12, weight: .medium)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(verbatim: Formatting.plays(track.plays))
                    .scaledFont(12, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(palette.text.opacity(0.86))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }

            // One-shot GPU horizontal scale keeps the glowing share bar smooth with zero idle work
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.barTrack)
                Capsule()
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: palette.secondaryAccent, location: 0),
                                .init(color: palette.accent, location: 0.84),
                                .init(color: palette.text.opacity(0.95), location: 1),
                            ],
                            startPoint: barStart,
                            endPoint: barEnd
                        )
                    )
                    .shadow(color: palette.glowColour.opacity(0.58), radius: 5, y: 0)
                    .scaleEffect(x: barVisible ? share : 0.001, y: 1, anchor: barStart)
                    .animation(
                        instant ? nil : .spring(duration: 0.58, bounce: 0.08).delay(0.18 + Double(rowOffset) * 0.06),
                        value: shown
                    )
            }
            .frame(height: shareBarHeight)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, compactLayout ? 5.5 : 7.5)
        .background {
            rowShape
                .fill(
                    LinearGradient(
                        colors: [palette.cardSurface, palette.cardSurface.opacity(0.45)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    rowShape.strokeBorder(
                        LinearGradient(
                            colors: [palette.text.opacity(0.20), palette.hairline.opacity(0.45)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.5
                    )
                }
        }
        .accessibilityElement(children: .combine)
    }
}
