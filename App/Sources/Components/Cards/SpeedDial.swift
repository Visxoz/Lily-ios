import SwiftUI
import YTMCore

struct SpeedDial: View {
    let cards: [Card]
    /// The page's width inside its padding.
    let width: CGFloat

    @State private var page: Int? = 0

    private static let columns = 3
    private static let perPage = 9
    /// Past a phone's width, as on iPhone Duo's inner display, a page this wide is as tall as the screen, so the next
    /// one shows beside it instead.
    static let maxPageWidth: CGFloat = 420
    static let gap: CGFloat = 5
    static let radius: CGFloat = 10

    var body: some View {
        let pageWidth = min(width, Self.maxPageWidth)
        let cell = (pageWidth - CGFloat(Self.columns - 1) * Self.gap) / CGFloat(Self.columns)
        // The die ends the last page, as YouTube's does
        let totalTiles = cards.isEmpty ? 0 : cards.count + 1
        let pageCount = (totalTiles + Self.perPage - 1) / Self.perPage
        // Every page as tall as a full one, so the dots stay put, a lone page as tall as its rows
        let rows = pageCount > 1 ? 3 : Self.rows(totalTiles)
        VStack(spacing: 16) {
            ScrollView(.horizontal) {
                SpeedDialPages(
                    cards: cards,
                    totalTiles: totalTiles,
                    pageCount: pageCount,
                    rows: rows,
                    pageWidth: pageWidth,
                    cell: cell
                )
                .equatable()
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne))
            .scrollPosition(id: $page)
            .scrollIndicators(.hidden)
            .contentMargins(.leading, Metrics.pagePadding, for: .scrollContent)
            // Room after the last page for it to scroll to the front, so its dot can light.
            .contentMargins(.trailing, Metrics.pagePadding + width - pageWidth, for: .scrollContent)
            .scrollClipDisabled()
            if pageCount > 1 {
                PageDots(count: pageCount, current: min(page ?? 0, pageCount - 1))
            }
        }
        .padding(.bottom, 8)
        // A fresh feed starts from its first page, as the page itself starts from the top.
        .onChange(of: cards) { page = 0 }
    }

    static func rows(_ count: Int) -> Int {
        (count + columns - 1) / columns
    }
}

/// Equatable so horizontal page swipes redraw only the dots
private struct SpeedDialPages: View, Equatable {
    private static let columns = 3
    private static let perPage = 9

    let cards: [Card]
    let totalTiles: Int
    let pageCount: Int
    let rows: Int
    let pageWidth: CGFloat
    let cell: CGFloat

    var body: some View {
        let pageHeight = CGFloat(rows) * cell + CGFloat(max(rows - 1, 0)) * SpeedDial.gap
        LazyHStack(alignment: .top, spacing: 2 * Metrics.pagePadding) {
            ForEach(0..<pageCount, id: \.self) { index in
                let start = index * Self.perPage
                let count = min(Self.perPage, totalTiles - start)
                Grid(horizontalSpacing: SpeedDial.gap, verticalSpacing: SpeedDial.gap) {
                    ForEach(0..<SpeedDial.rows(count), id: \.self) { row in
                        let rowStart = start + row * Self.columns
                        let rowEnd = min(rowStart + Self.columns, start + count)
                        GridRow {
                            ForEach(rowStart..<rowEnd, id: \.self) { slot in
                                if slot < cards.count {
                                    SpeedDialTile(card: cards[slot], size: cell)
                                } else {
                                    SpeedDialDie(cards: cards, size: cell)
                                }
                            }
                        }
                    }
                }
                .frame(width: pageWidth, height: pageHeight, alignment: .topLeading)
                .id(index)
            }
        }
    }
}

private struct SpeedDialTile: View {
    let card: Card
    let size: CGFloat

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    private static let shade = LinearGradient(
        stops: [.init(color: .clear, location: 0), .init(color: Theme.titleShade, location: 0.6)],
        startPoint: .top,
        endPoint: .bottom
    )

    var body: some View {
        Button { app.activate(card) } label: {
            ZStack(alignment: .bottom) {
                ArtworkView(
                    url: card.thumbnail, size: size, round: card.kind == .artist, radius: 0,
                    pixelEdge: ImagePipeline.cardEdge
                )
                HStack(spacing: 2) {
                    Text(card.title)
                        .scaledFont(13, weight: .semibold)
                        .foregroundStyle(theme.onColour)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if card.route != nil {
                        IconView(icon: .chevron, size: 16, colour: theme.onColour)
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .padding(.bottom, 6)
                .padding(.top, 8)
                // On the title, not the tile, so the strip grows with the text
                .background(Self.shade)
            }
            .frame(width: size, height: size)
            // Dark behind an artist's round art, so the strip darkens its corners evenly
            .background(card.kind == .artist ? Color.black : theme.elevated)
            .clipShape(RoundedRectangle(cornerRadius: SpeedDial.radius))
            .overlay {
                if let track = card.track {
                    SpeedDialPlayingRing(trackId: track.id)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale(scale: 0.97))
        // The subtitle the tile has no room for says what it is, as a card's does.
        .accessibilityLabel(card.subtitle.isEmpty ? card.title : "\(card.title), \(card.subtitle)")
        .contextMenu {
            CardMenu(card: card)
            Button("Remove from Speed dial", role: .destructive) { app.hideFromSpeedDial(card) }
        }
    }
}

/// Apart so changing songs redraws only the ring rather than every tile
private struct SpeedDialPlayingRing: View {
    let trackId: String

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        if app.player.current?.id == trackId {
            RoundedRectangle(cornerRadius: SpeedDial.radius + 3)
                .strokeBorder(theme.text, lineWidth: 2)
                .padding(-3)
        }
    }
}

private struct SpeedDialDie: View {
    let cards: [Card]
    let size: CGFloat

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        Button {
            if let card = cards.randomElement() { app.play(card) }
        } label: {
            ZStack {
                let glow = [theme.accent.opacity(0.35), theme.accent.opacity(0)]
                let light = theme.isLight
                let dot = theme.accent.mix(with: theme.onColour, by: light ? 0.45 : 0.6).opacity(light ? 1 : 0.75)
                light ? theme.elevated : Color.black
                // Two corner glows, as on YouTube's
                RadialGradient(colors: glow, center: .topTrailing, startRadius: 0, endRadius: size * 0.6)
                RadialGradient(colors: glow, center: .bottomLeading, startRadius: 0, endRadius: size * 0.6)
                // A die's three, corner to corner.
                ForEach(-1...1, id: \.self) { step in
                    Circle()
                        .fill(dot)
                        .frame(width: size * 0.2, height: size * 0.2)
                        .offset(x: CGFloat(step) * size * 0.26, y: CGFloat(step) * size * 0.26)
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: SpeedDial.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale(scale: 0.97))
        .accessibilityLabel("Play one at random")
    }
}

private struct PageDots: View {
    let count: Int
    let current: Int

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .fill(index == current ? theme.text : theme.textDim)
                    .frame(width: 8, height: 8)
            }
        }
        .animation(Theme.normal, value: current)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(current + 1) of \(count)")
    }
}
