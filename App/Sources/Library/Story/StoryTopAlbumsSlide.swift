import SwiftUI
import YTMCore

/// Deep emerald album spotlight with a layered sleeve stack, pressing spec card and shelf
struct StoryTopAlbumsSlide: View {
    private static let heroSleeve: CGFloat = 148
    private static let compactHeroSleeve: CGFloat = 124
    private static let stackPeek: CGFloat = 12
    private static let compactStackPeek: CGFloat = 10
    private static let shelfSleeve: CGFloat = 64
    private static let padShelfSleeve: CGFloat = 96
    private static let shelfTileInset: CGFloat = 3
    private static let gridSleeve: CGFloat = 46

    let albums: [ReplayYearStory.RankedAlbum]
    let palette: StorySlidePalette
    let shown: Bool

    /// Scales with Dynamic Type so ViewThatFits shifts to the two by two shelf under larger text sizes
    @ScaledMetric(relativeTo: .footnote) private var shelfColumnWidth: CGFloat = 68
    @Environment(\.storyCompact) private var compactLayout
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var heroSleeveSize: CGFloat { compactLayout ? Self.compactHeroSleeve : Self.heroSleeve }
    private var stackPeekSize: CGFloat { compactLayout ? Self.compactStackPeek : Self.stackPeek }
    private var usePadShelf: Bool { !compactLayout && Fold.isPad && horizontalSizeClass == .regular }

    var body: some View {
        let hero = albums.first
        let shelf = Array(albums.dropFirst().prefix(4))

        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 8)

            StorySlideTitle(icon: .album, kicker: "Albums", title: "Top albums", palette: palette)
                .storyEntrance(step: 0, shown: shown)

            if let hero {
                gatefoldHero(hero)
                    .padding(.top, compactLayout ? 10 : 14)
                    .storyEntrance(step: 1, shown: shown)
            }

            if !shelf.isEmpty {
                StoryHairline(colour: palette.accent.opacity(0.24))
                    .padding(.top, compactLayout ? 10 : 14)
                    .storyEntrance(step: 2, shown: shown)

                recordShelf(shelf)
                    .padding(.top, compactLayout ? 10 : 12)
                    .storyEntrance(step: 2, shown: shown)
            }

            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gatefoldHero(_ album: ReplayYearStory.RankedAlbum) -> some View {
        VStack(alignment: .leading, spacing: compactLayout ? 9 : 12) {
            HStack(alignment: .center, spacing: compactLayout ? 12 : 14) {
                ZStack(alignment: .leading) {
                    StoryEchoSleeve(
                        size: heroSleeveSize * 0.92,
                        cornerRadius: 11,
                        palette: palette,
                        offsetX: stackPeekSize,
                        offsetY: 4,
                        rotation: 4,
                        shown: shown
                    )

                    StoryArtworkSlot(
                        url: album.thumbnail,
                        title: album.name,
                        size: heroSleeveSize,
                        cornerRadius: 11,
                        tier: ImagePipeline.cardEdge,
                        glow: palette.glowColour
                    )
                    .overlay {
                        sleeveSheen(cornerRadius: 11)
                    }
                }
                .padding(.trailing, stackPeekSize)

                pressingSpecCard(album)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(album.name)
                    .scaledFont(compactLayout ? 21 : 24, weight: .bold)
                    .tracking(-0.35)
                    .foregroundStyle(palette.text)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                if !album.artistName.isEmpty {
                    Text(album.artistName)
                        .scaledFont(compactLayout ? 14 : 15, weight: .medium)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(heroAccessibilityLabel(album))
    }

    /// Reads the album title and artist before stats even though the spec card sits beside the sleeve
    private func heroAccessibilityLabel(_ album: ReplayYearStory.RankedAlbum) -> String {
        var parts = [1.formatted(), album.name]
        if !album.artistName.isEmpty { parts.append(album.artistName) }
        parts.append(Formatting.plays(album.plays))
        if album.minutes > 0 { parts.append(StoryFormatting.minutes(album.minutes)) }
        if album.uniqueSongs > 1 { parts.append(Formatting.songs(album.uniqueSongs)) }
        return parts.joined(separator: ", ")
    }

    private func pressingSpecCard(_ album: ReplayYearStory.RankedAlbum) -> some View {
        VStack(alignment: .leading, spacing: compactLayout ? 4 : 5) {
            StoryRankBadge(rank: 1, palette: palette, size: compactLayout ? 20 : 22)

            StoryHairline(colour: palette.accent.opacity(0.24))
                .padding(.vertical, compactLayout ? 1 : 2)

            Text(verbatim: Formatting.plays(album.plays))
                .scaledFont(15, weight: .bold)
                .monospacedDigit()
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.55)

            if album.minutes > 0 {
                Text(verbatim: StoryFormatting.minutes(album.minutes))
                    .scaledFont(13, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(palette.accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
            }

            if album.uniqueSongs > 1 {
                Text(verbatim: Formatting.songs(album.uniqueSongs))
                    .scaledFont(12, weight: .medium)
                    .monospacedDigit()
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, compactLayout ? 8 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .storyCardSurface(palette: palette, cornerRadius: 15, accentRim: true)
    }

    private func recordShelf(_ shelf: [ReplayYearStory.RankedAlbum]) -> some View {
        ViewThatFits(in: .horizontal) {
            horizontalShelf(shelf)
            compactGridShelf(shelf)
        }
    }

    private func horizontalShelf(_ shelf: [ReplayYearStory.RankedAlbum]) -> some View {
        let sleeveSize = usePadShelf ? Self.padShelfSleeve : Self.shelfSleeve
        let columnWidth = max(sleeveSize + Self.shelfTileInset * 2, shelfColumnWidth)
        return HStack(alignment: .top, spacing: 8) {
            ForEach(Array(shelf.enumerated()), id: \.element.id) { offset, album in
                let rank = offset + 2
                VStack(alignment: .leading, spacing: 6) {
                    sleevedCover(album, rank: rank, size: sleeveSize, radius: 9)
                        .frame(maxWidth: .infinity)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(album.name)
                            .scaledFont(12, weight: .semibold)
                            .foregroundStyle(palette.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.55)
                        Text(verbatim: Formatting.plays(album.plays))
                            .scaledFont(11, weight: .medium)
                            .monospacedDigit()
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.55)
                    }
                    .padding(.horizontal, 3)
                    .padding(.bottom, 3)
                }
                .padding(Self.shelfTileInset)
                .frame(
                    minWidth: columnWidth,
                    idealWidth: columnWidth,
                    maxWidth: shelf.count == 4 ? .infinity : max(columnWidth, 120),
                    alignment: .leading
                )
                .storyCardSurface(palette: palette, cornerRadius: 12)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func compactGridShelf(_ shelf: [ReplayYearStory.RankedAlbum]) -> some View {
        StoryPairGrid(items: shelf, spacing: compactLayout ? 8 : 10) { index, album in
            HStack(alignment: .center, spacing: 8) {
                sleevedCover(album, rank: index + 2, size: Self.gridSleeve, radius: 7)
                VStack(alignment: .leading, spacing: 2) {
                    Text(album.name)
                        .scaledFont(13, weight: .semibold)
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Text(verbatim: Formatting.plays(album.plays))
                        .scaledFont(11, weight: .medium)
                        .monospacedDigit()
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.60)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(compactLayout ? 7 : 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .storyCardSurface(palette: palette, cornerRadius: 13)
            .accessibilityElement(children: .combine)
        }
    }

    private func sleevedCover(
        _ album: ReplayYearStory.RankedAlbum,
        rank: Int,
        size: CGFloat,
        radius: CGFloat
    ) -> some View {
        let badgeShape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return StoryArtworkSlot(
            url: album.thumbnail,
            title: album.name,
            size: size,
            cornerRadius: radius,
            tier: ImagePipeline.smallEdge,
            shadow: false
        )
        .overlay {
            sleeveSheen(cornerRadius: radius)
        }
        .overlay(alignment: .topLeading) {
            Text(verbatim: StoryFormatting.rank(rank))
                .storyTelemetry(10, weight: .bold)
                .foregroundStyle(palette.theme.textInverse)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background {
                    badgeShape
                        .fill(palette.accentGradient)
                        .shadow(color: palette.theme.shadowSoft, radius: 3, y: 1)
                }
                .storyRankAccessibility(rank)
                .padding(4)
        }
    }

    /// Delicate top-edge sheen giving square sleeves a crisp laminated finish
    private func sleeveSheen(cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [palette.text.opacity(0.24), palette.text.opacity(0)],
                    startPoint: .top,
                    endPoint: .center
                )
            )
    }
}
