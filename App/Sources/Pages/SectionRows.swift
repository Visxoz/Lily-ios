import SwiftUI
import YTMCore

/// The views are siblings in the page's lazy stack, so a long track list is built only as it scrolls in.
struct SectionRows: View {
    let section: YTMCore.Section
    /// The page's width inside its padding.
    let width: CGFloat
    /// The rows a search over the page leaves, by index, nil for all of them
    var rows: [Int]?

    @Environment(\.libraryLayout) private var libraryLayout
    /// Set on the Library page alone, whose previews the layout may cut short
    @Environment(\.sortedList) private var preview
    @Environment(\.restOfList) private var rest
    @Environment(\.fromSearch) private var fromSearch
    /// Holds the latest section and pending batches so new batches never re-diff visible rows
    @State private var playBox = SectionPlayBox()

    var body: some View {
        let section = shownSection
        let cut = libraryLayout?.preview(section, list: preview, width: width)
        if !section.title.isEmpty {
            // Podcasts always link on, as their page holds episodes too
            SectionHeader(title: section.title, more: section.more, seeAll: cut != nil || preview == .podcasts ? preview?.route : nil)
        }
        switch section {
        case .tracks(let tracks):
            let _ = playBox.update(section: tracks, rest: rest, fromSearch: fromSearch)
            if tracks.title.isEmpty {
                TrackColumns()
                    .padding(.horizontal, Metrics.pagePadding)
            }
            // Kept whole with each row's own index, so a tap, drag or number still goes by the full list
            if let rows {
                ForEach(rows, id: \.self) { index in
                    let track = tracks.tracks[index]
                    SectionTrack(
                        box: playBox,
                        track: track,
                        index: index,
                        number: tracks.numbered ? track.trackNumber ?? index + 1 : index + 1,
                        numbered: tracks.numbered
                    )
                    .equatable()
                }
            } else {
                ForEach(tracks.tracks.indices, id: \.self) { index in
                    let track = tracks.tracks[index]
                    SectionTrack(
                        box: playBox,
                        track: track,
                        index: index,
                        number: tracks.numbered ? track.trackNumber ?? index + 1 : index + 1,
                        numbered: tracks.numbered
                    )
                    .equatable()
                }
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

    /// Cards narrowed to those found, as unlike songs they go by nothing but themselves
    private var shownSection: YTMCore.Section {
        guard let rows, case .cards(var cards) = section else { return section }
        cards.cards = rows.map { cards.cards[$0] }
        return .cards(cards)
    }
}

extension LibraryLayout {
    /// First two compact grid rows of a Library list's grid, the list showing as many, nil when it shows whole
    func preview(_ section: YTMCore.Section, list: LibraryList?, width: CGFloat) -> [Card]? {
        guard list != nil, self != .grid, width > 0, case .cards(let shown) = section, shown.layout == .grid else { return nil }
        let count = 2 * Metrics.cardColumns(width: width, compact: true).count
        return shown.cards.count > count ? Array(shown.cards.prefix(count)) : nil
    }
}

/// Non-observed holder updated in place by `SectionRows`, keeping `SectionTrack` light and equatable
private final class SectionPlayBox {
    var section: TrackSection?
    var rest: PageModel.Remainder?
    var fromSearch = false

    func update(section: TrackSection, rest: PageModel.Remainder?, fromSearch: Bool) {
        self.section = section
        self.rest = rest
        self.fromSearch = fromSearch
    }

    func play(at index: Int, in app: AppModel) {
        guard let section else { return }
        // Search's landing lists the songs its results started
        if fromSearch, section.tracks.indices.contains(index) { app.history.recordSearchPlay(section.tracks[index]) }
        app.player.play(section, at: index, rest: rest?.page, hidingListened: rest?.hidesListened == true, read: rest?.read)
    }
}

private struct SectionTrack: View, Equatable {
    let box: SectionPlayBox
    let track: Track
    let index: Int
    let number: Int
    let numbered: Bool

    @Environment(AppModel.self) private var app

    static func == (lhs: SectionTrack, rhs: SectionTrack) -> Bool {
        lhs.box === rhs.box
            && lhs.track == rhs.track
            && lhs.index == rhs.index
            && lhs.number == rhs.number
            && lhs.numbered == rhs.numbered
    }

    var body: some View {
        TrackRow(track: track, number: number, numbered: numbered) {
            box.play(at: index, in: app)
        }
        .modifier(EntryDrag(track: track, index: index))
        .padding(.horizontal, Metrics.pagePadding)
    }
}

extension EnvironmentValues {
    /// The partly loaded page a list's first section leads, so a row tap queues the batches still to come
    @Entry var restOfList: PageModel.Remainder?
    /// Search's results, whose songs played are kept for its landing
    @Entry var fromSearch = false
}
