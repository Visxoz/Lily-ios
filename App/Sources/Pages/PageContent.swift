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
    @State private var selection = TrackSelection()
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
    /// YTMCore's title for Library's playlists
    private static let playlistsTitle = String(localized: "Playlists")
    /// YTMCore's title for an artist's albums
    private static let albumsTitle = String(localized: "Albums")

    /// The scroll view's width, the bar's height over it, and the column iPhone Duo keeps its tabs in down one side.
    private nonisolated struct Frame: Equatable {
        var width: CGFloat = 0
        var top: CGFloat = 0
        var side: CGFloat = 0
    }

    /// The stack's identity for a section, so a jump finds one not yet built, typed so it never lands on a row's index
    private nonisolated struct SectionID: Hashable {
        let index: Int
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
        .safeAreaInset(edge: .bottom, spacing: 0) { SelectionBar(page: page, route: route, model: model, selection: selection) }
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
        .environment(\.trackSelection, selection)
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
        case .folder: .folder
        case .localPlaylist: .queue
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
        let playlists = route == .library ? page.sections.firstIndex { $0.title == Self.playlistsTitle } : nil
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if route == .home {
                    Greeting()
                }
                if route == .library {
                    LibraryChips(sections: page.sections) { position.scrollTo(id: SectionID(index: $0), anchor: .top) }
                    if let model {
                        PinnedRow(model: model, width: width)
                    }
                    FoldersRow()
                    // Made signed out, kept through sign ins
                    LocalLibraryRows()
                    // None yet, still importable
                    if playlists == nil {
                        SectionHeader(title: Self.playlistsTitle, more: nil)
                            .environment(\.importsPlaylists, true)
                    }
                }
                if !isSplit, let header {
                    headerView(header, source: source, bannerWidth: bannerWidth)
                }
                if route == .libraryPlaylists {
                    FoldersRow()
                }
                let ownPlaylist = app.ownPlaylist(model) == nil ? nil : model
                // Loaded whole, as a step landing after a delete would bring the row back
                let uploadRows = app.isSignedIn && page.more == nil && route.listsUploadedSongs ? model : nil
                // The top artist's section is the banner above
                ForEach(shownSections.map(SectionID.init), id: \.self) { id in
                    let index = id.index
                    SectionRows(section: page.sections[index], width: width)
                        // Its own songs are the first section's; any after are YouTube's suggestions.
                        .environment(\.ownPlaylist, index == 0 ? ownPlaylist : nil)
                        .environment(\.uploadRows, index == 0 ? uploadRows : nil)
                        .environment(\.importsPlaylists, index == playlists)
                        .environment(\.sortedList, sortedList(page.sections[index]))
                        .environment(\.libraryLayout, libraryLayout)
                        .environment(\.filtersReleases, route == .explore && app.isSignedIn && page.sections[index].holdsReleases)
                    if route.listsNewReleases && page.sections[index].isEmpty && foundNone(page.sections[index]) {
                        Text("No new releases from the artists you follow yet.")
                            .scaledFont(15)
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, Metrics.pagePadding)
                    }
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
        // The mask stands in for the scroll view's clip, past the sides only while Now Playing shrinks the screen
        // and past top and bottom otherwise, so the safe area easing in on a tab's first page doesn't clip the tint
        .scrollClipDisabled()
        .mask { PastEdgesMask() }
        .scrollPosition($position)
        .modifier(FastScroller(position: $position, enabled: page.wantsFastScroller(on: route)) { page.letter(at: $0, sorts: app.librarySorts, on: route) })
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

    /// Emptied by Your artists once what fills it is read, card lists waiting on Release Radar too
    private func foundNone(_ section: YTMCore.Section) -> Bool {
        guard app.isSignedIn, app.newReleases == .yourArtists, app.libraryArtists != nil else { return false }
        if case .tracks = section { return true }
        return app.radarRead && !app.radarOffline
    }

    /// Albums lead an artist's page when chosen, drawn first so Play still takes the songs leading the page
    private var shownSections: [Int] {
        guard case .artist = route, app.albumsByArtist,
              let albums = page.sections.firstIndex(where: { $0.title == Self.albumsTitle })
        else { return Array(page.sections.indices.dropFirst(topArtist == nil ? 0 : 1)) }
        return [albums] + page.sections.indices.filter { $0 != albums }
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
        let layout = libraryLayout
        let width = frame.width - 2 * Metrics.pagePadding
        // At the size each section draws, as the art URL names it
        let cardEdge = CardView.artPixels(scale: displayScale)
        let gridEdge = layout?.artPixels(width: width, scale: displayScale) ?? cardEdge
        var cards: [String] = []
        var grids: [String] = []
        for section in page.sections {
            guard case .cards(let s) = section, [.carousel, .grid, .speedDial].contains(s.layout) else { continue }
            let grid = s.layout == .grid
            // Only what a cut preview shows, cut as SectionRows does
            let cut = layout?.preview(section, list: sortedList(section), width: width)
            let urls = (cut ?? s.cards).compactMap(\.thumbnail)
            if grid && gridEdge != cardEdge { grids += urls } else { cards += urls }
        }
        // Page order when one size, else Library's pinned carousel on top first
        await ImagePipeline.shared.prefetch(cards, pixelEdge: cardEdge)
        await ImagePipeline.shared.prefetch(grids, pixelEdge: gridEdge)
    }

    /// Layout of the Library lists this page shows, nil for any other page
    private var libraryLayout: LibraryLayout? {
        route.sortsLibrary ? app.libraryLayout : nil
    }

    /// The list a Library page section previews, nil on any other page
    private func sortedList(_ section: YTMCore.Section) -> LibraryList? {
        route == .library ? LibraryList(section, on: route) : nil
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
