import SwiftUI
import YTMCore

/// The views are siblings in the page's lazy stack, so a long track list is built only as it scrolls in.
struct SectionRows: View {
    let section: YTMCore.Section
    /// The page's width inside its padding.
    let width: CGFloat

    @Environment(\.libraryLayout) private var libraryLayout
    /// Set on the Library page alone, whose previews the layout may cut short
    @Environment(\.sortedList) private var preview

    var body: some View {
        let cut = libraryLayout?.preview(section, list: preview, width: width)
        if !section.title.isEmpty {
            // Podcasts always link on, as their page holds episodes too
            SectionHeader(title: section.title, more: section.more, seeAll: cut != nil || preview == .podcasts ? preview?.route : nil)
        }
        switch section {
        case .tracks(let tracks):
            if tracks.title.isEmpty {
                TrackColumns()
                    .padding(.horizontal, Metrics.pagePadding)
            }
            ForEach(tracks.tracks.indices, id: \.self) { index in
                SectionTrack(section: tracks, index: index)
            }
        case .cards(let cards):
            switch cards.layout {
            case .carousel:
                CarouselRow(cards: cards.cards)
                    .padding(.bottom, 8)
            case .grid where width > 0:
                let shown = cut ?? cards.cards
                if libraryLayout == .list {
                    ForEach(shown.indices, id: \.self) { index in
                        CardRow(card: shown[index])
                            .padding(.horizontal, Metrics.pagePadding)
                    }
                } else {
                    CardGrid(cards: shown, width: width, compact: libraryLayout == .compact)
                }
            case .chipRows:
                GenreRows(cards: cards.cards)
                    .padding(.bottom, 8)
            case .chips where width > 0:
                GenreGrid(cards: cards.cards, width: width)
            case .speedDial where width > 0:
                SpeedDial(cards: cards.cards, width: width)
            case .top:
                if let card = cards.cards.first {
                    TopResultCard(card: card)
                }
            case .grid, .chips, .speedDial:
                // Until the page's width is measured, so no card is sized to nothing.
                EmptyView()
            }
        }
    }
}

extension LibraryLayout {
    /// First two compact grid rows of a Library list's grid, the list showing as many, nil when it shows whole
    func preview(_ section: YTMCore.Section, list: LibraryList?, width: CGFloat) -> [Card]? {
        guard list != nil, self != .grid, width > 0, case .cards(let shown) = section, shown.layout == .grid else { return nil }
        let count = 2 * Metrics.cardColumns(width: width, compact: true).count
        return shown.cards.count > count ? Array(shown.cards.prefix(count)) : nil
    }

    /// The decode its grid sections draw, so a prefetch asks for the same
    func artPixels(width: CGFloat, scale: CGFloat) -> Int {
        switch self {
        case .grid: CardView.artPixels(scale: scale)
        case .compact: ArtworkImage.pixels(edge: Metrics.cardColumns(width: width, compact: true).cell, scale: scale)
        case .list: ArtworkImage.pixels(edge: Metrics.rowArt, scale: scale)
        }
    }
}

private struct SectionTrack: View {
    let section: TrackSection
    let index: Int

    @Environment(AppModel.self) private var app

    var body: some View {
        let track = section.tracks[index]
        TrackRow(
            track: track,
            number: section.numbered ? track.trackNumber ?? index + 1 : index + 1,
            numbered: section.numbered
        ) { app.player.play(section, at: index) }
        .modifier(EntryDrag(track: track, index: index))
        .padding(.horizontal, Metrics.pagePadding)
    }
}
