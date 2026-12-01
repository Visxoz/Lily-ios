import SwiftUI
import YTMCore
import YTMPlayback

struct PageContent: View {
    let page: Page
    let route: Route
    /// Nil for a page held on the device, as the songs played are.
    var model: PageModel?

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var frame = Frame()
    @State private var position = ScrollPosition(edge: .top)
    @State private var sticky = StickyTitleState()
    @State private var backdrop: PageBackdrop?
    @State private var isWide = false
    @State private var dialog: PlaylistDialog?
    @State private var newName = ""
    /// Past its own fade in.
    @State private var arrived = false
    /// The page awaits a further step; set after each change, so the change still reads the page before it.
    @State private var stepDue = false

    /// How long a loaded page takes to fade in over its skeleton (`PageScreen`).
    static let arrival = 0.45

    /// So a page opened again starts in its colour. Keyed by URL and a banner's width, which its frost is cut to; the
    /// height isn't known until the header is measured, and doesn't change it.
    private static var backdrops: [String: PageBackdrop] = [:]

    /// The scroll view's width, the bar's height over it, and the column iPhone Duo keeps its tabs in down one side.
    private nonisolated struct Frame: Equatable {
        var width: CGFloat = 0
        var top: CGFloat = 0
        var side: CGFloat = 0
    }

    private nonisolated struct TintSource: Hashable {
        let url: String
        let pixels: Int
        let width: Int?

        var key: String { width.map { "\(url):w\($0)" } ?? url }
    }

    var body: some View {
        // Read once, as a top artist's header is built afresh each time
        let header = shownHeader
        let bannerWidth = bannerPixelWidth(header)
        let source = tintSource(header, bannerWidth: bannerWidth)
        // Not a Group, so a change of layout doesn't restart the tasks below.
        ZStack {
            if #available(iOS 27.1, *), let split = splitHeader {
                ArrangementView {
                    // At the foot of its half, under the thumb, unless it is too tall to fit.
                    ViewThatFits(in: .vertical) {
                        headerView(split, source: source, bannerWidth: bannerWidth).frame(maxHeight: .infinity, alignment: .bottom)
                        ScrollView { headerView(split, source: source, bannerWidth: bannerWidth) }
                    }
                } secondary: {
                    scroller(header, source: source, bannerWidth: bannerWidth)
                }
                .arrangementViewStyle(.split)
                .background(alignment: .top) { tint(header, source: source).modifier(PastEdges()) }
            } else {
                scroller(header, source: source, bannerWidth: bannerWidth)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { isWide = $0 }
        // The scroll view is a new one, at the top, either side of the change.
        .onChange(of: splitHeader == nil) { sticky.shown = false }
        .background { theme.panel.modifier(PastEdges()).ignoresSafeArea() }
        .navigationTitle(page.header?.title ?? "")
        .toolbarTitleDisplayMode(.inline)
        .toolbar {
            if let header = page.header {
                ToolbarItem(placement: .principal) {
                    StickyTitle(title: header.title, canPlay: canPlay, isSplit: splitHeader != nil, state: sticky) {
                        app.perform(.play, on: page)
                    }
                }
            }
        }
        .modifier(Refresh(model: model))
        .task(id: source) {
            // Cleared, as a refreshed search may lose its top artist
            guard let source else {
                backdrop = nil
                return
            }
            // Held in the view too, as another page may empty the cache while this one stays in a stack.
            if let cached = Self.backdrops[source.key] {
                backdrop = cached
                return
            }
            if let found = await ArtworkColours.backdrop(url: source.url, pixelEdge: source.pixels, maxWidth: source.width) {
                backdrop = found
                // Emptied once full rather than evicted one by one: past 64 pages, a revisit only fades in again.
                if Self.backdrops.count >= 64 { Self.backdrops.removeAll() }
                Self.backdrops[source.key] = found
            }
        }
        // The cards' art is fetched as the page is built, rather than as each scrolls in, and stops once it is left.
        .task(id: [cardCount, model?.replacements ?? 0]) { await prefetchArt() }
        .task {
            try? await Task.sleep(for: .seconds(Self.arrival))
            arrived = true
        }
        .environment(\.showsPinBadges, route.showsPinBadges)
        .environment(\.historyRows, route == .history ? model.map(HistoryRows.youtube) ?? HistoryRows.local : nil)
        .modifier(PlaylistDialogs(dialog: $dialog, name: $newName, title: page.header?.title ?? "", model: model))
        .modifier(UploadDialog(model: model))
    }

    /// An album's or playlist's header, beside its tracks rather than over them.
    private var splitHeader: PageHeader? {
        guard Fold.isSplit(sizeClass, isWide: isWide), let header = page.header, !header.banner, header.thumbnail != nil else { return nil }
        return header
    }

    private func tint(_ header: PageHeader?, source: TintSource?) -> PageTint {
        let shown = shownBackdrop(source)
        // Tinted, not frosted, under a banner on a wide screen, where more glass would read as a band of blur.
        let frosted = isWide && header?.banner == true ? nil : shown?.frosted
        return PageTint(colour: shown?.tint ?? Theme.routeTint(route), frosted: frosted, top: frame.top)
    }

    private func shownBackdrop(_ source: TintSource?) -> PageBackdrop? {
        backdrop ?? source.flatMap { Self.backdrops[$0.key] }
    }

    /// A search led by an artist, which opens as the artist's page does
    private var topArtist: Card? {
        guard case .search(_, nil) = route, case .cards(let top)? = page.sections.first, top.layout == .top,
              let card = top.cards.first, card.kind == .artist, card.thumbnail != nil
        else { return nil }
        return card
    }

    /// The page's header, else its top artist's, as a banner
    private var shownHeader: PageHeader? {
        page.header ?? topArtist.map {
            let label = String(localized: "Artist")
            // No count, the subtitle repeats the label
            return PageHeader(label: label, title: $0.title, subtitle: $0.subtitle == label ? "" : $0.subtitle, thumbnail: $0.thumbnail, banner: true)
        }
    }

    private var headerIcon: Icon? {
        switch route {
        case .downloads: .download
        case .yourFiles: .note
        case .history: .history
        default: nil
        }
    }

    private func headerView(_ header: PageHeader, source: TintSource?, bannerWidth: Int?) -> PageHeaderView {
        // A top artist stands in for the page
        let artist = topArtist
        return PageHeaderView(
            header: header,
            icon: headerIcon,
            canPlay: canPlay || artist != nil,
            canShuffle: canPlay || header.shufflePlaylistId != nil,
            canRadio: header.radioId != nil || artist != nil,
            backdrop: shownBackdrop(source),
            topInset: frame.top,
            bannerPixelWidth: bannerWidth,
            bannerPixels: source?.pixels,
            extendsBanner: frame.side > 0,
            isWide: isWide,
            download: canPlay && Downloads.isDownloadable(route) ? DownloadButton(route: route, page: page) : nil,
            link: artist?.link ?? route.link,
            model: model,
            topResult: artist,
            edit: app.ownPlaylist(model) == nil ? nil : { which in
                newName = header.title
                dialog = which
            }
        ) { action in
            guard let artist else { return app.perform(action, on: page) }
            if action == .radio { app.startRadio(from: artist) } else { app.play(artist) }
        }
    }

    private func scroller(_ header: PageHeader?, source: TintSource?, bannerWidth: Int?) -> some View {
        let isSplit = splitHeader != nil
        let width = frame.width - 2 * Metrics.pagePadding
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if route == .home {
                    Greeting()
                }
                if route == .library, let model {
                    PinnedRow(model: model, width: width)
                }
                if !isSplit, let header {
                    headerView(header, source: source, bannerWidth: bannerWidth)
                }
                let ownPlaylist = app.ownPlaylist(model) == nil ? nil : model
                // Loaded whole, as a step landing after a delete would bring the row back
                let uploadRows = app.isSignedIn && page.more == nil && route.listsUploadedSongs ? model : nil
                // The top artist's section is the banner above
                ForEach(page.sections.indices.dropFirst(topArtist == nil ? 0 : 1), id: \.self) { index in
                    SectionRows(section: page.sections[index], width: width)
                        // Its own songs are the first section's; any after are YouTube's suggestions.
                        .environment(\.ownPlaylist, index == 0 ? ownPlaylist : nil)
                        .environment(\.uploadRows, index == 0 ? uploadRows : nil)
                }
                // The rest loads while the page is on screen (`PageScreen`), or as these scroll in.
                if let more = page.more {
                    VStack(alignment: .leading, spacing: 0) {
                        if more.isShelves {
                            SectionBones(layouts: model?.shelvesToCome ?? [])
                        } else if case .cards? = page.sections.first {
                            GridBones()
                        } else {
                            TrackBones(count: 3, art: true)
                        }
                    }
                    .skeleton()
                    .task(id: model?.step) {
                        guard route.pagesOnScroll else { return }
                        // A step that pushes these off screen cancels this before it asks for the next.
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        await model?.loadMore(in: app)
                    }
                    // Gone before the shelves fading in over them show; songs pop in, so theirs go at once.
                    .transition(more.isShelves ? .opacity.animation(.linear(duration: 0.18)) : .identity)
                }
            }
            // A step's shelves fade in once the page's own fade is over, so the two don't compound.
            .animation(arrived && stepDue ? .easeOut(duration: 0.4) : nil, value: page.sections.count)
            .onChange(of: page.more != nil, initial: true) { stepDue = $1 }
            .padding(.bottom, Metrics.pageBottom)
            .background(alignment: .top) {
                if !isSplit {
                    tint(header, source: source).modifier(PastEdges())
                }
            }
        }
        // The mask stands in for the scroll view's clip so it can run past the sides (`PastEdges`). It overhangs top
        // and bottom as the safe area eases in on a tab's first page, briefly clipping the tint, bar while Now
        // Playing shrinks the screen, whose edges still clip.
        .scrollClipDisabled()
        .mask { PastEdgesMask() }
        .scrollPosition($position)
        .onChange(of: model?.replacements) { position.scrollTo(edge: .top) }
        .modifier(StickyEdge(state: sticky, isSplit: isSplit))
        // Beside the header, the tracks' half alone.
        .onGeometryChange(for: Frame.self) { proxy in
            Frame(
                width: proxy.size.width, top: proxy.safeAreaInsets.top,
                side: max(proxy.safeAreaInsets.leading, proxy.safeAreaInsets.trailing)
            )
        } action: { measured in
            var measured = measured
            // Held while searching, as the bar losing its filters would reload the banner
            if app.isSearching, topArtist != nil, frame.width > 0 { measured.top = frame.top }
            frame = measured
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > Metrics.stickyTitleAfter
        } action: { _, shown in
            sticky.shown = shown
        }
        .tracksScroll()
    }

    private var canPlay: Bool {
        !page.headerTracks.isEmpty
    }

    /// So a further step that adds cards fetches their art too, and one that only adds songs fetches nothing.
    private var cardCount: Int {
        page.sections.reduce(0) { count, section in
            if case .cards(let s) = section { count + s.cards.count } else { count }
        }
    }

    /// Song rows load their own art as they come on screen, so a long playlist's isn't all downloaded at once. The
    /// chips and the top result draw none of this art, or their own, so they are left out.
    private func prefetchArt() async {
        // Each step would ask again for every card so far; these cards load their own as they scroll in.
        guard !route.pagesOnScroll else { return }
        // The first screen's own loads go first, so none is asked for twice.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        var cards: [String] = []
        for case .cards(let s) in page.sections where [.carousel, .grid, .speedDial].contains(s.layout) {
            cards += s.cards.compactMap(\.thumbnail)
        }
        await ImagePipeline.shared.prefetch(cards, pixelEdge: CardView.artPixels(scale: displayScale))
    }

    private func tintSource(_ header: PageHeader?, bannerWidth: Int?) -> TintSource? {
        guard let header, let url = header.thumbnail, !header.banner || bannerWidth != nil else { return nil }
        let artPixels = ArtworkImage.pixels(edge: PageHeaderView.artEdge(header, topInset: frame.top), scale: displayScale)
        // A square photo fills a banner's width, so wide screens don't stretch it
        // shortcut: the open Duo decodes the unseen height too, about 13 MB, cut it in ImagePipeline if memory tells
        let pixels = topArtist == nil ? artPixels : max(artPixels, bannerWidth ?? 0)
        return TintSource(url: url, pixels: pixels, width: bannerWidth)
    }

    /// A banner's width in pixels, which its decode and the tint's are cut to so they share it; none until measured.
    private func bannerPixelWidth(_ header: PageHeader?) -> Int? {
        guard header?.banner == true, frame.width > 0 else { return nil }
        return Int((frame.width * displayScale).rounded(.up))
    }
}

/// Its own view, so a pin or unpin redraws only this row, not the whole page.
private struct PinnedRow: View {
    let model: PageModel
    let width: CGFloat

    var body: some View {
        if let pinned = model.pinned {
            SectionRows(section: pinned, width: width)
                .environment(\.showsPinBadges, false)
        }
    }
}

private struct Greeting: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Text(plain: Self.greeting(hour: Calendar.current.component(.hour, from: .now)))
            .scaledFont(32, weight: .heavy)
            .foregroundStyle(theme.text)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, Metrics.pagePadding)
            .frame(height: Metrics.greetingHeight, alignment: .bottom)
    }

    private static func greeting(hour: Int) -> LocalizedStringResource {
        switch hour {
        case 4..<12: "Good morning"
        case 12..<18: "Good afternoon"
        case 18..<23: "Good evening"
        default: "Good night"
        }
    }
}

/// While Now Playing's zoom shrinks the screen, the page runs past its sides to hide the black behind; only then, or
/// a sliding page would overlap the one beside it.
private struct PastEdges: ViewModifier {
    static let width: CGFloat = 16

    @Environment(AppModel.self) private var app

    static func shown(in app: AppModel) -> Bool {
        app.sheet == .nowPlaying || app.nowPlayingShown
    }

    func body(content: Content) -> some View {
        content.padding(.horizontal, Self.shown(in: app) ? -Self.width : 0)
    }
}

/// A view of its own so Now Playing opening or closing redraws only the clip.
private struct PastEdgesMask: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Rectangle()
            .padding(.vertical, PastEdges.shown(in: app) ? 0 : -PageTint.overscroll)
            .modifier(PastEdges())
            .ignoresSafeArea()
    }
}

/// Whether the page has scrolled past its header, apart from the page so crossing it redraws only the bar.
@Observable private final class StickyTitleState {
    var shown = false

    /// Beside the tracks the header never scrolls away, so neither is it repeated in the bar.
    func isShown(split: Bool) -> Bool {
        shown && !split
    }
}

private struct StickyTitle: View {
    let title: String
    let canPlay: Bool
    let isSplit: Bool
    let state: StickyTitleState
    let play: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        let shown = state.isShown(split: isSplit)
        HStack(spacing: 10) {
            if canPlay {
                PlayButton(size: 30, action: play)
            }
            Text(title)
                .scaledFont(17, weight: .heavy)
                .foregroundStyle(theme.text)
                .lineLimit(1)
        }
        .opacity(shown ? 1 : 0)
        .animation(Theme.normal, value: shown)
    }
}

/// The tint runs unbroken under the bar, whose edge shows only with the sticky title.
private struct StickyEdge: ViewModifier {
    let state: StickyTitleState
    let isSplit: Bool

    func body(content: Content) -> some View {
        content.scrollEdgeEffectHidden(!state.isShown(split: isSplit), for: .top)
    }
}

private struct Refresh: ViewModifier {
    let model: PageModel?

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        if let model {
            content.refreshable { await model.refresh(in: app) }
        } else {
            content
        }
    }
}

private extension Continuation {
    var isShelves: Bool {
        if case .shelves = self { true } else { false }
    }
}
