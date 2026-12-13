import SwiftUI
import YTMCore

/// Builds its model in its own body, not the parent's, so what building it reads (the account, and
/// the history for Home) never re-runs the tab tree or Search.
struct PageScreen: View {
    let route: Route

    @Environment(AppModel.self) private var app

    var body: some View {
        // A mood chip swaps Home's feed in place, each with its own model
        let shown = route == .home && app.isSignedIn ? app.homeMood.map(Route.homeMood) ?? route : route
        PageBody(route: shown, app: app)
            .id(shown)
    }
}

private struct PageBody: View {
    let route: Route

    @State private var model: PageModel
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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

    init(route: Route, app: AppModel) {
        self.route = route
        _model = State(initialValue: PageModel(route: route, app: app))
    }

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
            // Marks read only while hiding, as they change each minute an episode plays
            .onChange(of: hiddenListened) { model.rearrange(in: app) }
            .onChange(of: startedEpisodes) { model.rearrange(in: app) }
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
                    // Rising, it reads as arriving rather than switched on.
                    .transition(.asymmetric(
                        insertion: (reduceMotion ? AnyTransition.opacity : .opacity.combined(with: .offset(y: 16)))
                            .animation(.easeOut(duration: PageContent.arrival)),
                        removal: .opacity.animation(.easeOut(duration: 0.16))
                    ))
            }
        }
        // Still behind the rising page, so nothing shows through the gap it leaves.
        .background { theme.panel.ignoresSafeArea() }
        .animation(.easeOut(duration: 0.3), value: model.page != nil)
        .task(id: Visit(page: app.pageGeneration, foreground: scenePhase != .background)) {
            guard scenePhase != .background else {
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
        .task(id: model.step) {
            guard let song = likelyTap, song.id != warmedTrackID else { return }
            guard (try? await Task.sleep(for: Self.warmAfter)) != nil else { return }
            // Shuffled Play starts anywhere, read here so other settings don't redraw the page
            guard route.isSearch || app.settings.value.shuffle == .off else { return }
            if let previous = warmedTrackID { app.player.dropGuess(previous) }
            warmedTrackID = song.id
            app.player.warmGuess(song)
        }
        .onDisappear {
            if let id = warmedTrackID {
                app.player.dropGuess(id)
                warmedTrackID = nil
            }
        }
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

    @ToolbarContentBuilder private func toolbarItems(listSort: ListSort?) -> some ToolbarContent {
        if route.listsUploads && app.isSignedIn {
            ToolbarItem(placement: .topBarTrailing) { UploadButton() }
        }
        if let list = LibraryList(route) {
            ToolbarItem(placement: .topBarTrailing) { SortMenu(list: list, whole: true) { Image(icon: .sort) } }
        }
        // Explore's own lists have it in their headers
        if route.listsNewReleases && route != .explore && app.isSignedIn {
            ToolbarItem(placement: .topBarTrailing) { ReleasesMenu { Image(icon: .filter) } }
        }
        if let id = sortableList {
            ToolbarItem(placement: .topBarTrailing) { ListSortMenu(id: id, sort: listSort) }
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

    /// A playlist's or album's ID while it has songs to order
    private var sortableList: String? {
        guard let id = route.listID, case .tracks(let shown)? = model.page?.sections.first, shown.tracks.count > 1 else { return nil }
        return id
    }

    private var oldestFirst: Bool? {
        show.map { app.oldestFirstShows.contains($0) }
    }

    private var hiddenListened: [String]? {
        show != nil && app.hidesListened || route == .libraryPodcasts ? app.player.listenedEpisodes : nil
    }

    /// Library's Podcasts page leads with them
    private var startedEpisodes: [String]? {
        route == .libraryPodcasts ? app.startedEpisodes.map(\.id) : nil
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

/// A playlist's or album's song order, kept in Settings by its ID, a new order starts unreversed
private struct ListSortMenu: View {
    let id: String
    let sort: ListSort?

    @Environment(AppModel.self) private var app

    var body: some View {
        let by = sort?.by ?? .added
        Menu {
            Picker(selection: Binding { by } set: { if $0 != by { app.settings.value.setListSort(id, by: $0, reversed: false) } }) {
                ForEach(LibrarySort.listSorts, id: \.self) { Text($0.listName).tag($0) }
            } label: {
                Text("Sort by")
            }
            Toggle("Reverse order", isOn: Binding { sort?.reversed == true } set: { app.settings.value.setListSort(id, by: by, reversed: $0) })
        } label: {
            Image(icon: .sort)
        }
        .accessibilityLabel("Sort by")
        .accessibilityValue(sort?.reversed == true ? String(localized: "\(by.listName), reversed") : by.listName)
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
