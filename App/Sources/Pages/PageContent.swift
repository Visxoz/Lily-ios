import SwiftUI
import UIKit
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
    @State private var newDescription = ""
    /// Past its own fade in.
    @State private var arrived = false
    /// The page awaits a further step; set after each change, so the change still reads the page before it.
    @State private var stepDue = false
    /// Typed in the search field, which narrows the loaded rows
    @Environment(\.rowQuery) private var query
    @State private var rowSearch: RowSearch?
    /// Nil while nothing is searched
    @State private var matches: RowMatches?

    /// How long a loaded page takes to fade in over its skeleton (`PageScreen`).
    static let arrival = 0.45

    /// So a page opened again starts in its colour. Keyed by URL and a banner's width, which its frost is cut to, the
    /// height isn't known until the header is measured, and doesn't change it.
    private static var backdrops: [String: PageBackdrop] = [:]
    private static var memoryObserver: (any NSObjectProtocol)?
    /// YTMCore's title for Library's playlists
    private static let playlistsTitle = String(localized: "Playlists")
    /// YTMCore's title for an artist's albums
    private static let albumsTitle = String(localized: "Albums")

    /// The scroll view's width, its top and bottom safe areas, and the column iPhone Duo keeps its tabs in down one side
    private nonisolated struct Frame: Equatable {
        var width: CGFloat = 0
        var top: CGFloat = 0
        var bottom: CGFloat = 0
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

    private nonisolated struct PrefetchKey: Hashable {
        let route: Route
        let cards: Int
        let replacements: Int
    }

    /// Unchanged sections share their storage, so comparing them is quick
    private nonisolated struct SearchKey: Equatable {
        let query: String
        let sections: [YTMCore.Section]
    }

    /// A section drawn, with the rows a search leaves of it
    private nonisolated struct ShownSection {
        let id: SectionID
        let rows: [Int]?
    }

    var body: some View {
        // Read once, as a top artist's header is built afresh each time
        let header = shownHeader
        let bannerWidth = bannerPixelWidth(header)
        let source = tintSource(header, bannerWidth: bannerWidth)
        let activeSearch = route.searchesRows && !query.isEmpty
        let searched = activeSearch ? searchedSections : []
        // Not a Group, so a change of layout doesn't restart the tasks below.
        ZStack {
            if #available(iOS 27.1, *), let split = splitHeader {
                ArrangementView {
                    // At the foot of its half, under the thumb, or mid-height on an iPad's taller one, unless too tall to fit
                    ViewThatFits(in: .vertical) {
                        headerView(split, source: source, bannerWidth: bannerWidth)
                            .frame(maxHeight: .infinity, alignment: Fold.isPad ? .center : .bottom)
                        ScrollView { headerView(split, source: source, bannerWidth: bannerWidth) }
                    }
                    // Only the tracks beside it are searched, so the header keeps its room under a keyboard
                    .ignoresSafeArea(.keyboard, edges: .bottom)
                } secondary: {
                    scroller(header, source: source, bannerWidth: bannerWidth, searched: searched)
                }
                .arrangementViewStyle(.split)
                .background(alignment: .top) { tint(header, source: source).modifier(PastEdges()) }
            } else {
                scroller(header, source: source, bannerWidth: bannerWidth, searched: searched)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SelectionBar(page: page, matches: matches, route: route, model: model, selection: selection)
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
                        app.perform(.play, on: page, from: model)
                    }
                }
            }
        }
        .modifier(Refresh(model: model))
        // Initial too, so a model outliving its view never keeps draining for a cleared field
        .onChange(of: query.isEmpty, initial: true) { _, empty in
            model?.searching = !empty
            if empty {
                if matches != nil { matches = nil }
            } else {
                model?.drainIfNeeded(in: app)
            }
        }
        .task(id: SearchKey(query: activeSearch ? query : "", sections: searched)) { await search(searched) }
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
            let found = await ArtworkColours.backdrop(url: source.url, pixelEdge: source.pixels, maxWidth: source.width)
            guard !Task.isCancelled else { return }
            backdrop = found
            if let found { Self.cacheBackdrop(found, for: source.key) }
        }
        // First-viewport cards prefetch off-main, cancelled when the view disappears or its route changes
        .task(id: PrefetchKey(route: route, cards: cardCount, replacements: model?.replacements ?? 0)) { await prefetchArt() }
        .task(id: page.more != nil) {
            guard page.more != nil, !arrived else { return }
            try? await Task.sleep(for: .seconds(Self.arrival))
            guard !Task.isCancelled else { return }
            arrived = true
        }
        .environment(\.showsPinBadges, route.showsPinBadges)
        .environment(\.trackSelection, selection)
        .environment(\.historyRows, route == .history ? model.map(HistoryRows.youtube) ?? HistoryRows.local : nil)
        .modifier(PlaylistDialogs(dialog: $dialog, name: $newName, description: $newDescription, title: page.header?.title ?? "", model: model))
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
            download: canPlay && Downloads.isDownloadable(route) ? DownloadButton(route: route, page: model?.ownOrder ?? page) : nil,
            link: artist?.link ?? route.link,
            model: model,
            topResult: artist,
            edit: app.ownPlaylist(model) == nil ? nil : { which in
                newName = header.title
                newDescription = header.description ?? ""
                dialog = which
            }
        ) { action in
            guard let artist else { return app.perform(action, on: page, from: model) }
            if action == .radio { app.startRadio(from: artist) } else { app.play(artist) }
        }
    }

    private func scroller(_ header: PageHeader?, source: TintSource?, bannerWidth: Int?, searched: [YTMCore.Section]) -> some View {
        let isSplit = splitHeader != nil
        let width = frame.width - 2 * Metrics.pagePadding
        let playlists = route == .library ? page.sections.firstIndex { $0.title == Self.playlistsTitle } : nil
        // Only what the search found, the header and Library's chips out of the way
        let searching = matches != nil
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if route.isHome {
                    Greeting()
                    HomeChips()
                }
                if route == .library {
                    let found = libraryFound(in: searched)
                    if !searching {
                        LibraryChips(sections: page.sections) { position.scrollTo(id: SectionID(index: $0), anchor: .top) }
                    }
                    if let model {
                        PinnedRow(model: model, width: width, rows: found?[0])
                    }
                    FoldersRow(found: found?[1])
                    // Made signed out, kept through sign ins
                    LocalLibraryRows(found: found.map { Array($0[2...]) })
                    // None yet, still importable
                    if !searching, playlists == nil {
                        SectionHeader(title: Self.playlistsTitle, more: nil)
                            .environment(\.importsPlaylists, true)
                    }
                }
                if !isSplit, !searching, let header {
                    headerView(header, source: source, bannerWidth: bannerWidth)
                }
                if route == .libraryPlaylists, !searching {
                    FoldersRow()
                }
                let ownPlaylist = app.ownPlaylist(model) == nil ? nil : model
                let reorderPlaylist = ownPlaylist != nil && app.listSort(on: route) == nil ? ownPlaylist : nil
                // Loaded whole, as a step landing after a delete would bring the row back
                let uploadRows = app.isSignedIn && page.more == nil && route.listsUploadedSongs ? model : nil
                let rest = model?.rest(in: app)
                // The top artist's section is the banner above
                ForEach(shownRows, id: \.id) { shown in
                    let index = shown.id.index
                    SectionRows(section: page.sections[index], width: width, rows: shown.rows)
                        // Its own songs are the first section's, any after are YouTube's suggestions
                        .environment(\.ownPlaylist, index == 0 ? ownPlaylist : nil)
                        .environment(\.reorderPlaylist, index == 0 ? reorderPlaylist : nil)
                        .environment(\.uploadRows, index == 0 ? uploadRows : nil)
                        .environment(\.restOfList, index == 0 ? rest : nil)
                        .environment(\.importsPlaylists, index == playlists)
                        // Uncut while searching, so no match hides behind See all
                        .environment(\.sortedList, searching ? nil : sortedList(page.sections[index]))
                        .environment(\.libraryLayout, libraryLayout)
                        .environment(\.filtersReleases, route == .explore && app.isSignedIn && page.sections[index].holdsReleases)
                        .environment(\.downloadsSection, route == .downloads ? DownloadsSection(page.sections[index]) : nil)
                    if route.listsNewReleases && page.sections[index].isEmpty && foundNone(page.sections[index]) {
                        Text("No new releases from the artists you follow yet.")
                            .scaledFont(15)
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, Metrics.pagePadding)
                    }
                }
                if case .artist(let id) = route, !searching, let name = page.header?.title {
                    ArtistReplayRows(id: id, name: name, width: width)
                }
                // Not while a further batch may still hold a match
                if let matches, page.more == nil, matches.foundNone(in: searched) {
                    ContentUnavailableView.search(text: query)
                        .padding(.top, 40)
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
                    .task(id: model?.visibleStep(in: app)) {
                        guard route.pagesOnScroll, let model, !model.loadsWhole(in: app) else { return }
                        // A step that pushes these off screen cancels this before it asks for the next.
                        await Task.yield()
                        guard !Task.isCancelled, model.visibleStep(in: app) != nil else { return }
                        await model.loadMore(in: app)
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
        // Hardware rectangular clip standing in for the scroll view's clip, avoiding an offscreen mask pass
        .scrollClipDisabled()
        .modifier(PastEdgesClip(top: frame.top, bottom: frame.bottom))
        .scrollPosition($position)
        // Off while searching, as its letters go by the whole list
        .modifier(FastScroller(position: $position, enabled: page.wantsFastScroller(on: route) && !searching) {
            page.letter(at: $0, sorts: app.librarySorts, listSort: app.listSort(on: route), on: route)
        })
        .onChange(of: model?.replacements) { position.scrollTo(edge: .top) }
        .modifier(StickyEdge(state: sticky, isSplit: isSplit))
        // Beside the header, the tracks' half alone.
        .onGeometryChange(for: Frame.self) { proxy in
            Frame(
                width: proxy.size.width, top: proxy.safeAreaInsets.top, bottom: proxy.safeAreaInsets.bottom,
                side: max(proxy.safeAreaInsets.leading, proxy.safeAreaInsets.trailing)
            )
        } action: { measured in
            var measured = measured
            // Held while searching, as the bar losing its filters would reload the banner
            if app.isSearching, topArtist != nil, frame.width > 0 { measured.top = frame.top }
            frame = measured
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            guard page.header != nil else { return false }
            return geometry.contentOffset.y + geometry.contentInsets.top > Metrics.stickyTitleAfter
        } action: { _, shown in
            sticky.shown = shown
        }
        .tracksScroll {
            // Give the other shelves the time it takes to scroll through Songs.
            guard case .searchShelves? = page.more, let model,
                  !app.skipsPrefetch, model.visibleStep(in: app) != nil
            else { return }
            Task {
                guard !app.skipsPrefetch, model.visibleStep(in: app) != nil, case .searchShelves? = model.page?.more else { return }
                await model.loadMore(in: app, ahead: true)
            }
        }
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

    /// Less any section a search found nothing in
    private var shownRows: [ShownSection] {
        shownSections.compactMap { index in
            let rows = matches?.rows(index, in: page.sections)
            return rows?.isEmpty == true ? nil : ShownSection(id: SectionID(index: index), rows: rows)
        }
    }

    /// What a search goes through, the page's sections, then while Library is searched its own rows as `libraryFound`
    /// reads them, folders and this phone's playlists go as cards by name alone, never drawn as such
    private var searchedSections: [YTMCore.Section] {
        guard route == .library, !query.isEmpty else { return page.sections }
        let library = app.locals.library
        let rows = { (cards: [Card]) in YTMCore.Section.cards(CardSection(title: "", cards: cards, layout: .carousel)) }
        return page.sections + [
            model?.pinned ?? rows([]),
            rows(app.folders.map { Card(kind: .playlist, id: $0.id.uuidString, title: $0.name) }),
            rows(library.playlists.map { Card(kind: .playlist, id: $0.id.uuidString, title: $0.title) }),
            // Signed in, Library doesn't show them
            rows(app.isSignedIn ? [] : library.saves(of: .album)),
            rows(app.isSignedIn ? [] : library.saves(of: .playlist)),
        ]
    }

    /// What a search left of Library's pins, folders, this phone's playlists, saved albums and saved playlists, nil
    /// while nothing is searched
    private func libraryFound(in searched: [YTMCore.Section]) -> [[Int]]? {
        guard let matches, searched.count >= page.sections.count + 5 else { return nil }
        let first = page.sections.count
        return (first..<first + 5).map { matches.rows($0, in: searched) }
    }

    /// Off the main actor, as reading 5,000 rows in Latin takes a while the first time
    private func search(_ sections: [YTMCore.Section]) async {
        guard !Task.isCancelled else { return }
        let text = query
        guard !sections.isEmpty, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if matches != nil { matches = nil }
            return
        }
        let typed = await offMain { RowQuery(text) }
        guard let typed, !Task.isCancelled else {
            if !Task.isCancelled, matches != nil { matches = nil }
            return
        }
        let search: RowSearch
        if let rowSearch {
            search = rowSearch
        } else {
            search = RowSearch()
            rowSearch = search
        }
        if let found = await search.matches(typed, in: sections), !Task.isCancelled { matches = found }
    }

    private static func cacheBackdrop(_ found: PageBackdrop, for key: String) {
        if memoryObserver == nil {
            memoryObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
            ) { _ in
                Task { @MainActor in PageContent.backdrops.removeAll() }
            }
        }
        // Emptied once full rather than evicted one by one, past 24 pages a revisit only fades in again
        if backdrops.count >= 24 { backdrops.removeAll() }
        backdrops[key] = found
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

    /// Prefetches only first-viewport cards on unmetered power-normal Wi-Fi, skipping search and scroll-paged lists
    private func prefetchArt() async {
        guard !route.pagesOnScroll, !route.isSearch, !app.skipsPrefetch else { return }
        // The first screen's own loads go first, so none is asked for twice.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled, !app.skipsPrefetch else { return }
        let layout = libraryLayout
        let width = frame.width - 2 * Metrics.pagePadding
        let sections = shownSections.map { page.sections[$0] }
        let firstGrid = sections.first { if case .cards(let s) = $0 { s.layout == .grid } else { false } }
        let cutCount = firstGrid.flatMap { layout?.preview($0, list: sortedList($0), width: width)?.count }
        let options = ArtworkPrefetch.Options(
            carousels: 2,
            gridLimit: min(cutCount ?? 6, 6),
            gridIsSmall: layout == .list
        )
        await ArtworkPrefetch.prefetch(sections, options: options)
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
        guard let header, let url = header.thumbnail else { return nil }
        if header.banner {
            // Wait for the measured width so ImagePipeline asks Google FIFE for a server-side smart crop
            guard let bannerWidth else { return nil }
            let heightPixels = PageHeaderView.bannerPixelHeight(displayScale: displayScale)
            return TintSource(url: url, pixels: heightPixels, width: bannerWidth)
        }
        return TintSource(url: url, pixels: ImagePipeline.playerEdge, width: nil)
    }

    /// A banner's quantised width in pixels, shared by its decode and tint, none until measured
    private func bannerPixelWidth(_ header: PageHeader?) -> Int? {
        guard header?.banner == true, frame.width > 0 else { return nil }
        return ImagePipeline.quantised(Int((frame.width * displayScale).rounded(.up)))
    }
}

/// Its own view, so a pin or unpin redraws only this row, not the whole page.
private struct PinnedRow: View {
    let model: PageModel
    let width: CGFloat
    /// While Library is searched, the pins found by index, nil for all of them
    let rows: [Int]?

    var body: some View {
        if let pinned = model.pinned, rows?.isEmpty != true {
            SectionRows(section: pinned, width: width, rows: rows)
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

extension EnvironmentValues {
    /// What's typed in the page's search field
    @Entry var rowQuery = ""
}

/// On Library's pages and playlists alone. Goes outside a page's loading, so the field's there from the start
struct RowSearchField: ViewModifier {
    let route: Route
    /// Off until there are rows to search, with no change in looks
    var enabled = true

    @State private var query = ""
    @State private var isSearching = false

    func body(content: Content) -> some View {
        if route.searchesRows {
            content
                .environment(\.rowQuery, query)
                .scrollDismissesKeyboard(.immediately)
                // Our own field, as iOS drops the glass off `searchable` ones while going between two pages with them
                .safeAreaBar(edge: .top) {
                    SearchField(prompt: "Search", query: $query, isSearching: $isSearching)
                        .allowsHitTesting(enabled)
                        .accessibilityHidden(!enabled)
                        .padding(.horizontal, Metrics.pagePadding)
                        .padding(.bottom, 8)
                }
                .onChange(of: isSearching) { if !$1 { query = "" } }
        } else {
            content
        }
    }
}

/// Clips the scroll view with a rectangular shape rather than an alpha mask, keeping 120 Hz scrolling off-screen free
private struct PastEdgesClip: ViewModifier {
    let top: CGFloat
    let bottom: CGFloat

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        let expanded = PastEdges.shown(in: app)
        content.clipShape(
            PastEdgesRect(
                horizontal: expanded ? PastEdges.width : 0,
                top: expanded ? top : PageTint.overscroll,
                bottom: expanded ? bottom : PageTint.overscroll
            )
        )
    }
}

private nonisolated struct PastEdgesRect: Shape {
    let horizontal: CGFloat
    let top: CGFloat
    let bottom: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(
            x: rect.minX - horizontal,
            y: rect.minY - top,
            width: rect.width + 2 * horizontal,
            height: rect.height + top + bottom
        ))
    }
}

private extension Continuation {
    var isShelves: Bool {
        switch self {
        case .shelves, .moodShelves, .searchShelves: true
        default: false
        }
    }
}
