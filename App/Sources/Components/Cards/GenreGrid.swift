import SwiftUI
import YTMCore

struct GenreGrid: View {
    let cards: [Card]
    let width: CGFloat

    var body: some View {
        let (count, cell) = Metrics.chipColumns(width: width)
        LazyVGrid(
            columns: Array(repeating: GridItem(.fixed(cell), spacing: Metrics.chipGap), count: count),
            spacing: Metrics.chipGap
        ) {
            ForEach(cards.indices, id: \.self) { index in
                GenreTile(card: cards[index])
            }
        }
        .padding(.horizontal, Metrics.pagePadding)
    }
}

struct GenreRows: View {
    let cards: [Card]

    var body: some View {
        ScrollView(.horizontal) {
            LazyHGrid(rows: Array(repeating: GridItem(.fixed(Metrics.chipHeight), spacing: Metrics.chipGap), count: 2), spacing: Metrics.chipGap) {
                ForEach(cards.indices, id: \.self) { index in
                    GenreTile(card: cards[index])
                        .frame(width: Metrics.chipMinWidth)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, Metrics.pagePadding, for: .scrollContent)
        .scrollClipDisabled()
    }
}

struct GenreTile: View {
    let card: Card

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius)
        Button { app.activate(card, displayScale: displayScale) } label: {
            Text(card.title)
                .scaledFont(20, weight: .bold)
                .foregroundStyle(theme.onColour)
                .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                .multilineTextAlignment(.leading)
                // Two lines are all the fixed-height chip holds at the larger text sizes.
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .frame(height: Metrics.chipHeight)
                .background { background }
                .clipShape(shape)
                .overlay(shape.strokeBorder(theme.onColour.opacity(0.18), lineWidth: 1))
                .contentShape(shape)
        }
        .buttonStyle(PressScale(scale: 0.97))
    }

    static let radius: CGFloat = 14

    private var background: some View {
        let seed = card.title.unicodeScalars.reduce(7) { ($0 * 31 + Int($1.value)) % 9973 }
        let (a, b) = (CGFloat(seed % 5), CGFloat(seed / 5 % 5))
        let colour = theme.accentBlend(Double(seed % 6) / 5)
        return LinearGradient(
            colors: [Color(rgb: colour), Color(rgb: colour.mixed(with: .black, weight: 0.36))],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay(alignment: .bottomTrailing) {
            orb(100 + 10 * a, colour)
                .offset(x: 30 - 6 * b, y: 50 - 5 * a)
            orb(48 + 8 * b, colour)
                .offset(x: -60 - 8 * a, y: 18 - 4 * b)
        }
    }

    private func orb(_ size: CGFloat, _ colour: RGB) -> some View {
        Circle()
            .fill(RadialGradient(colors: [Color(rgb: colour), Color(rgb: colour).opacity(0)], center: .center, startRadius: 0, endRadius: size / 2))
            .frame(width: size, height: size)
            .blendMode(.plusLighter)
            .opacity(0.6)
    }
}
