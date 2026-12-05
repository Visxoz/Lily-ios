import SwiftUI
import YTMCore

/// Builds its model in its own body, not the parent's, so what building it reads (the account, and
/// the history for Home) never re-runs the tab tree or Search.
struct PageScreen: View {
    let route: Route

    @Environment(AppModel.self) private var app

    var body: some View {
        PageBody(route: route, app: app)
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

    /// A new account or a return from the background, as Home may have aged; Control Centre and the like leave the app
    /// in the foreground.
    private struct Visit: Hashable {
        let account: Int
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
                if let song = section.tracks.first(where: { !$0.isBy(anyOf: blocked) }) { return song }
            }
            return nil
        default:
            return nil
        }
    }

    var body: some View {
        ZStack {
            switch model.phase {
            case .loading:
                status(.loading(route))
                    // Gone before the page is clear enough for the two to show through each other.
                    .transition(.asymmetric(insertion: .opacity, removal: .opacity.animation(.linear(duration: 0.18))))
            case .failed(let message):
                status(.failed(message: message) {
                    Task { await model.retry(in: app) }
                })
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
                    // Library's stays still for its shortcuts
                    .transition(.asymmetric(
                        insertion: (reduceMotion || route == .library ? AnyTransition.opacity : .opacity.combined(with: .offset(y: 16)))
                            .animation(.easeOut(duration: PageContent.arrival)),
                        removal: .opacity.animation(.easeOut(duration: 0.16))
                    ))
            }
        }
        // Still behind the rising page, so nothing shows through the gap it leaves.
        .background { theme.panel.ignoresSafeArea() }
        .animation(.easeOut(duration: 0.3), value: model.page != nil)
        .task(id: Visit(account: app.accountGeneration, foreground: scenePhase != .background)) {
            guard scenePhase != .background else {
                backgrounded = true
                return
            }
            let returning = backgrounded
            backgrounded = false
            await model.appear(in: app, returning: returning)
        }
        // Completes the page while it is on screen, so Home is saved whole.
        .task(id: model.step) {
            if !route.pagesOnScroll { await model.loadMore(in: app) }
        }
        // After a pause, so flicking through pages warms nothing
        .task(id: likelyTap?.id) {
            guard let song = likelyTap, (try? await Task.sleep(for: Self.warmAfter)) != nil else { return }
            // Shuffled Play starts anywhere, read here so other settings don't redraw the page
            guard route.isSearch || app.settings.value.shuffle == .off else { return }
            app.player.warmGuess(song)
        }
        .onDisappear { if let id = likelyTap?.id { app.player.dropGuess(id) } }
        // Read only where used: pins lead Library, folders take its playlists, albums may go by artist, and a saved
        // queue joins its playlists.
        .onChange(of: route == .library ? app.pinned : []) { model.rearrange(in: app) }
        .onChange(of: route.listsPlaylists ? app.filed : []) { model.rearrange(in: app) }
        .onChange(of: route.listsAlbums && app.albumsByArtist) { model.rearrange(in: app) }
        .onChange(of: route.listsPlaylists ? app.playlistsAdded : 0) { model.adoptCached(in: app) }
        .onChange(of: route.listsUploads ? app.uploadsSent : 0) { Task { await model.refresh(in: app) } }
        .toolbar {
            if route.listsUploads && app.isSignedIn {
                ToolbarItem(placement: .topBarTrailing) { UploadButton() }
            }
        }
    }

    /// Shortcuts stay, downloads need no network
    private func status(_ phase: PageStatus.Phase) -> some View {
        PageStatus(phase: phase, tint: Theme.routeTint(route))
            .safeAreaInset(edge: .top, spacing: 0) {
                if route == .library { LibraryShortcuts() }
            }
    }

    /// Its last row deleted too, as nothing else on an uploads list says how it fills
    private func isEmptyUploads(_ page: Page) -> Bool {
        guard route.listsUploads, page.more == nil else { return false }
        return page.sections.allSatisfy { section in
            switch section {
            case .tracks(let s): s.tracks.isEmpty
            case .cards(let s): s.cards.isEmpty
            }
        }
    }
}
