import SwiftUI
import YTMCore

/// The page's model is built in `PageBody`'s own body, not a parent's, so what building it reads (the account, and
/// the history for Home) never re-runs the tab tree or Search.
struct PageScreen: View {
    let route: Route

    @Environment(AppModel.self) private var app

    var body: some View {
        // A mood chip swaps Home's feed in place, each with its own model
        let shown = route == .home && app.isSignedIn ? app.homeMood.map(Route.homeMood) ?? route : route
        PageBody(route: shown)
            .id(shown)
    }
}

/// Builds the page's model once, as a `State` holding it directly would build and drop one, sorting its list, each redraw
private final class ModelHolder {
    private var model: PageModel?

    func model(for route: Route, in app: AppModel) -> PageModel {
        if let model { return model }
        let built = PageModel(route: route, app: app)
        model = built
        return built
    }
}

private struct PageBody: View {
    let route: Route

    @State private var holder = ModelHolder()
    @Environment(AppModel.self) private var app
    @Environment(\.isBackgrounded) private var isBackgrounded
    @Environment(\.offPage) private var offPage
    @Environment(\.theme) private var theme
    /// The app went to the background with the page on screen, so the next visit is a return to the app, not the page.
    @State private var backgrounded = false
    /// Warmed track ID, kept so `PageBody` never observes block lists in `body`
    @State private var warmedTrackID: String?

    /// A new account, music language or region, or a return from the background, as Home may have aged; Control Centre and the like leave the app
    /// in the foreground.
    private struct Visit: Hashable {
        let page: Int
        let foreground: Bool
    }

    private nonisolated struct PodcastMarks: Equatable {
        let hidesListened: Bool
        let listened: [String]?
        let started: [String]?
    }

    private var model: PageModel { holder.model(for: route, in: app) }

    private static let warmAfter = Duration.seconds(1)

    /// The song likeliest tapped, never a blocked artist's
    private var likelyTap: Track? {
        switch route {
        case .album, .playlist, .podcast, .search:
            let blocked = app.blocked
            for case .tracks(let section) in model.page?.sections ?? [] {
                if let song = section.tracks.first(where: { !$0.isBy(anyOf: blocked) && !app.isBlocked(song: $0) }) { return song }
            }
            return nil
        default:
            return nil
        }
    }

    var body: some View {
        let listSort = app.listSort(on: route)
        // Split up, as one chain is too long for the type checker
        loaded
            .onChange(of: app.hidesExplicit) { model.rearrange(in: app) }
            .onChange(of: route.losesPodcasts && app.hidesPodcasts) { model.rearrange(in: app) }
            // Turning podcasts back on refreshes Library so its Podcasts shelf loads
            .onChange(of: route == .library ? app.hidesPodcasts : false) { wasHidden, nowHidden in
                if wasHidden, !nowHidden { Task { await model.refresh(in: app) } }
            }
            .onChange(of: oldestFirst) {
                model.rearrange(in: app)
                model.drainIfNeeded(in: app)
            }
            .onChange(of: listSort) {
                model.rearrange(in: app)
                model.drainIfNeeded(in: app)
            }
            // Marks read only while on page, as they change each minute an episode plays
            .onChange(of: podcastMarks) {
                if !offPage { model.rearrange(in: app) }
            }
            // Here, not in the model, as its init runs mid-body, kept over a mood's feed which lists none
            .onChange(of: route == .home ? model.page?.chips : nil, initial: true) { _, chips in
                if let chips, !chips.isEmpty, chips != app.homeChips { app.homeChips = chips }
            }
            .toolbar { toolbarItems(listSort: listSort) }
    }

    private var loaded: some View {
        ZStack {
            switch model.phase {
            case .loading:
                PageStatus(phase: .loading(route), tint: Theme.routeTint(route))
                    // Gone before the page is clear enough for the two to show through each other.
                    .transition(.asymmetric(insertion: .opacity, removal: .opacity.animation(.linear(duration: 0.18))))
            case .failed(let message):
                PageStatus(phase: .failed(message: message) {
                    Task { await model.retry(in: app) }
                }, tint: Theme.routeTint(route))
                    // Downloads and the like still open offline
                    .overlay(alignment: .top) { if route == .library { LibraryChips() } }
            case .loaded(let page) where isEmptyUploads(page):
                // An empty scroll over it, so a pull still refreshes and the tint stays put under the bar
                ScrollView { Color.clear.containerRelativeFrame(.vertical) }
                    .background {
                        PageStatus(phase: .empty("Songs you upload to YouTube Music show up here."), tint: Theme.routeTint(route))
                    }
                    .refreshable { await model.refresh(in: app) }
                    .navigationTitle(page.header?.title ?? "")
            case .loaded(let page):
                PageContent(page: page, route: route, model: model)
                    // A fade in place, so the page settles over its skeleton rather than sliding in under it.
                    .transition(.asymmetric(
                        insertion: .opacity.animation(.easeOut(duration: PageContent.arrival)),
                        removal: .opacity.animation(.easeOut(duration: 0.16))
                    ))
            }
        }
        // Behind the fading page, so nothing shows through as it and the skeleton cross.
        .background { theme.panel.ignoresSafeArea() }
        .animation(.easeOut(duration: 0.3), value: model.page != nil)
        .modifier(RowSearchField(route: route, enabled: model.page.map { !isEmptyUploads($0) } ?? false))
        .task(id: Visit(page: app.pageGeneration, foreground: !isBackgrounded)) {
            guard !isBackgrounded else {
                backgrounded = true
                return
            }
            let returning = backgrounded
            backgrounded = false
            await model.appear(in: app, returning: returning)
        }
        // Completes the page while it is on screen, so Home, own playlists and locally sorted lists load whole.
        .task(id: model.step) {
            if model.loadsWhole(in: app) { await model.loadMore(in: app) }
        }
        // After a pause, so flicking through pages warms nothing
        .task(id: offPage || isBackgrounded ? nil : model.step) {
            guard !offPage, !isBackgrounded else { return dropGuess() }
            guard let song = likelyTap, song.id != warmedTrackID else { return }
            guard (try? await Task.sleep(for: Self.warmAfter)) != nil else { return }
            // Shuffled Play starts anywhere
            guard route.isSearch || app.shuffle == .off else { return }
            if let previous = warmedTrackID { app.player.dropGuess(previous) }
            warmedTrackID = song.id
            app.player.warmGuess(song)
        }
        .onDisappear(perform: dropGuess)
        // Read only where used, pins lead Library, folders take its playlists, its lists are sorted, and a saved
        // queue joins its playlists
        .onChange(of: route == .library ? app.pinned : []) { model.rearrange(in: app) }
        .onChange(of: route.listsPlaylists ? app.filed : []) { model.rearrange(in: app) }
        .onChange(of: route == .home ? app.hiddenFromSpeedDial : []) { model.rearrange(in: app) }
        .onChange(of: route.sortsLibrary ? app.librarySorts : [:]) { old, new in
            model.rearrange(in: app)
            // YouTube's order changed too, so its preview or later batches would be the old one's
            if app.refetched(from: old, to: new).contains(route) {
                Task { await model.refresh(in: app) }
            } else {
                model.drainIfNeeded(in: app)
            }
        }
        .onChange(of: route.sortsLibrary ? app.libraryReversed : []) {
            model.rearrange(in: app)
            model.drainIfNeeded(in: app)
        }
        // Library's artists once a session, and Release Radar's due artists on each visit
        .task(id: route.listsNewReleases && app.newReleases == .yourArtists ? [app.accountGeneration, app.artistsAsked] : nil) {
            // A task runs on every appear whatever its id
            guard route.listsNewReleases, app.isSignedIn, app.newReleases == .yourArtists else { return }
            async let artists: Void = app.readLibraryArtists()
            await app.refreshReleaseRadar()
            await artists
        }
        .onChange(of: route.listsNewReleases ? app.yourReleases : nil) { model.rearrange(in: app) }
        .onChange(of: route.listsPlaylists ? app.playlistsAdded : 0) { model.adoptCached(in: app) }
        .onChange(of: route.listsUploads ? app.uploadsSent : 0) { Task { await model.refresh(in: app) } }
    }

    private func dropGuess() {
        guard let id = warmedTrackID else { return }
        app.player.dropGuess(id)
        warmedTrackID = nil
    }

    @ToolbarContentBuilder private func toolbarItems(listSort: ListSort?) -> some ToolbarContent {
        if route.listsUploads && app.isSignedIn {
            ToolbarItem(placement: .topBarTrailing) { UploadButton() }
        }
        if let list = route.librarySortList {
            ToolbarItem(placement: .topBarTrailing) { SortMenu(list: list, whole: true) { Image(icon: .sort) } }
        }
        // Explore's own lists have it in their headers
        if route.listsNewReleases && route != .explore && app.isSignedIn {
            ToolbarItem(placement: .topBarTrailing) { ReleasesMenu { Image(icon: .filter) } }
        }
        if let id = sortableList {
            ToolbarItem(placement: .topBarTrailing) {
                ListSortMenu(
                    id: id,
                    sort: listSort,
                    sorts: route == .libraryUploadedArtists ? LibrarySort.cardSorts : LibrarySort.listSorts,
                    usesDefaultLabel: !route.listsUploads
                )
            }
        }
        if let show, model.sortsOldestFirst {
            ToolbarItem(placement: .topBarTrailing) { EpisodeSortMenu(show: show) }
        }
        if show != nil {
            ToolbarItem(placement: .topBarTrailing) { HideListenedMenu() }
        }
    }

    /// A show's playlist ID, nil on other pages so they never read the shows' orders
    private var show: String? {
        if case .podcast(let id) = route { id } else { nil }
    }

    /// The page's sort ID once its first section has something to order
    private var sortableList: String? {
        guard let id = route.listID, let first = model.page?.sections.first, first.itemCount > 1 else { return nil }
        return id
    }

    private var oldestFirst: Bool? {
        show.map { app.oldestFirstShows.contains($0) }
    }

    /// Gated on `!offPage` so episode plays behind another tab or Now Playing don't rearrange off-screen pages
    private var podcastMarks: PodcastMarks? {
        guard !offPage, show != nil || route == .libraryPodcasts else { return nil }
        let hides = show != nil && app.hidesListened
        return PodcastMarks(
            hidesListened: hides,
            listened: hides || route == .libraryPodcasts ? app.player.listenedEpisodes : nil,
            started: route == .libraryPodcasts ? app.startedEpisodes.map(\.id) : nil
        )
    }

    /// Its last row deleted too, as nothing else on an uploads list says how it fills
    private func isEmptyUploads(_ page: Page) -> Bool {
        guard route.listsUploads, page.more == nil else { return false }
        return page.sections.allSatisfy(\.isEmpty)
    }
}

/// A show's order, kept in Settings by its playlist ID
private struct EpisodeSortMenu: View {
    let show: String

    @Environment(AppModel.self) private var app

    var body: some View {
        ChoiceMenu(
            label: "Sort by", choices: [(false, "Newest first"), (true, "Oldest first")],
            selection: Binding { app.oldestFirstShows.contains(show) } set: { oldest in
                var shows = app.settings.value.oldestFirstShows
                if oldest { shows.insert(show) } else { shows.remove(show) }
                app.settings.value.oldestFirstShows = shows
            }
        ) { _ in Image(icon: .sort) }
    }
}

/// One choice for every show, kept in Settings
private struct HideListenedMenu: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Menu {
            Toggle("Hide listened", isOn: Binding { app.hidesListened } set: { app.settings.value.hidesListened = $0 })
        } label: {
            Image(icon: .filter)
        }
        .accessibilityLabel("Filter")
    }
}
