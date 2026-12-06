import SwiftUI
import YTMCore

extension EnvironmentValues {
    /// Pinned cards show a badge: on Library and its See all pages.
    @Entry var showsPinBadges = false
}

struct CardView: View {
    let card: Card
    let width: CGFloat
    /// Small cells decode at their own size rather than the shared one
    var compact = false

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.displayScale) private var displayScale

    /// Carousel and grid cards share one decode, so art already seen in a carousel draws at once.
    static func artPixels(scale: CGFloat) -> Int {
        ArtworkImage.pixels(edge: Metrics.cardWidth, scale: scale)
    }

    var body: some View {
        Button { app.activate(card, displayScale: displayScale) } label: {
            VStack(alignment: .leading, spacing: 4) {
                ArtworkView(
                    url: card.thumbnail, size: width, round: card.kind == .artist, radius: Metrics.cardArtRadius,
                    pixelEdge: compact ? nil : Self.artPixels(scale: displayScale), shadow: (theme.shadowSoft, 8, 6)
                )
                    .padding(.bottom, 4)
                CardText(card: card, weight: .semibold, spacing: 4)
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale(scale: 0.97))
        .contextMenu { CardMenu(card: card) }
    }
}

/// A card laid out as a song row, for the list layout of Library
struct CardRow: View {
    let card: Card

    @Environment(AppModel.self) private var app
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Button { app.activate(card, displayScale: displayScale) } label: {
            HStack(spacing: Metrics.rowSpacing) {
                ArtworkView(url: card.thumbnail, size: Metrics.rowArt, round: card.kind == .artist)
                CardText(card: card, weight: .medium, spacing: 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, Metrics.rowPadding)
            .frame(height: Metrics.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
        .contextMenu { CardMenu(card: card) }
    }
}

/// Title and subtitle, shared by cards and their rows
private struct CardText: View {
    let card: Card
    let weight: Font.Weight
    let spacing: CGFloat

    @Environment(\.theme) private var theme
    @Environment(\.showsPinBadges) private var showsPinBadges

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            Text(card.title)
                .scaledFont(15, weight: weight)
                .foregroundStyle(theme.text)
            HStack(spacing: 4) {
                if showsPinBadges { PinBadge(card: card) }
                Text(card.subtitle)
                    .scaledFont(13)
                    .foregroundStyle(theme.textSecondary)
            }
        }
        .lineLimit(1)
    }
}

/// Its own view, so a pin redraws the badge rather than the card.
private struct PinBadge: View {
    let card: Card

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        if app.isPinned(card) {
            IconView(icon: .pin, size: 14, colour: theme.accent)
                .accessibilityLabel("Pinned to your library")
        }
    }
}

struct CarouselRow: View {
    let cards: [Card]

    var body: some View {
        Carousel {
            ForEach(cards.indices, id: \.self) { index in
                CardView(card: cards[index], width: Metrics.cardWidth)
            }
        }
    }
}

struct Carousel<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: Metrics.cardGap) { content }
                .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, Metrics.pagePadding, for: .scrollContent)
        .scrollClipDisabled()
    }
}

struct CardGrid: View {
    let cards: [Card]
    let width: CGFloat
    var compact = false

    var body: some View {
        let (count, cell) = Metrics.cardColumns(width: width, compact: compact)
        LazyVGrid(
            columns: Array(repeating: GridItem(.fixed(cell), spacing: Metrics.cardGap, alignment: .top), count: count),
            alignment: .leading,
            spacing: Metrics.cardGap * 2
        ) {
            ForEach(cards.indices, id: \.self) { index in
                CardView(card: cards[index], width: cell, compact: compact)
            }
        }
        .padding(.horizontal, Metrics.pagePadding)
    }
}
