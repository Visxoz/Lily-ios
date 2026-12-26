import CoreSpotlight
import SwiftUI
import YTMCore

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Namespace private var transition

    var body: some View {
        // The Duo's system bar reports a second tap as the same tab set again
        TabView(selection: Binding { app.tab } set: {
            if $0 == .home, app.tab == .home { app.reselectedHome() }
            if app.tab != $0 { app.tab = $0 }
        }) {
            Tab(value: AppTab.home) {
                TabRoot(tab: .home, transition: transition) { PageScreen(route: .home) }
            } label: {
                HomeTabLabel()
            }
            Tab(value: AppTab.explore) {
                TabRoot(tab: .explore, transition: transition) { PageScreen(route: .explore) }
            } label: {
                TabLabel(tab: .explore, selected: false)
            }
            Tab(value: AppTab.library) {
                TabRoot(tab: .library, transition: transition) { LibraryScreen() }
            } label: {
                TabLabel(tab: .library, selected: false)
            }
            Tab(value: AppTab.history) {
                TabRoot(tab: .history, transition: transition) { HistoryScreen() }
            } label: {
                TabLabel(tab: .history, selected: false)
            }
            Tab(value: AppTab.search, role: .search) {
                TabRoot(tab: .search, transition: transition) { SearchScreen() }
            }
        }
        .modifier(RootSheets(transition: transition))
        .modifier(RootTheme())
        .task { await app.followTheme() }
        .task { await app.followMirroredSettings() }
        // NSCache needn't let go of anything when memory runs short, so the artwork Back or a scroll would reuse goes.
        .task {
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didReceiveMemoryWarningNotification) {
                ImagePipeline.shared.purge(keeping: app.player.current?.thumbnail)
                PageContent.dropBackdrops()
            }
        }
        .modifier(FollowPlayer())
        .modifier(FollowAppearance())
        .modifier(HingeCheck())
        .modifier(KeepScreenOn())
        .modifier(OpenLinks())
        .modifier(BackgroundPhase())
    }
}

extension EnvironmentValues {
    /// True only while the scene is in `.background`, isolating descendants from `.active` / `.inactive` flips
    @Entry var isBackgrounded = false
}

/// Observes `scenePhase` once at the root so Control Centre and Face ID never invalidate the view tree
private struct BackgroundPhase: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.environment(\.isBackgrounded, scenePhase == .background)
    }
}

/// Apart from RootView, so opening or closing any sheet never rebuilds the 5-tab tree
private struct RootSheets: ViewModifier {
    let transition: Namespace.ID

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content
            .sheet(item: presented { $0 != .nowPlaying && $0 != .recogniseSong }) { SheetContent(sheet: $0) }
            // Full screen rather than a sheet, so a swipe down is the zoom's own close, not a slide away then a zoom.
            .fullScreenCover(item: presented { $0 == .nowPlaying }) {
                SheetContent(sheet: $0).navigationTransition(.zoom(sourceID: app.tab, in: transition))
            }
            .fullScreenCover(item: presented { $0 == .recogniseSong }) { SheetContent(sheet: $0) }
    }

    private func presented(_ shows: @escaping (AppSheet) -> Bool) -> Binding<AppSheet?> {
        Binding {
            app.sheet.flatMap { shows($0) ? $0 : nil }
        } set: { sheet in
            if sheet == nil, let current = app.sheet, shows(current) { app.sheet = nil }
        }
    }
}

/// Apart from RootView, so an artwork-accent change never rebuilds the 5-tab tree
private struct RootTheme: ViewModifier {
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content
            .environment(\.theme, app.theme)
            .preferredColorScheme(app.theme.preferredScheme)
            .tint(app.theme.accent)
    }
}

/// Reads `app.tab` locally so tab switches never invalidate `RootView`
private struct HomeTabLabel: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        TabLabel(tab: .home, selected: app.tab == .home)
    }
}

/// lily:// links and Spotlight results, which both carry a link, and the downloads Spotlight lists
private struct OpenLinks: ViewModifier {
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content
            .onOpenURL { open($0.absoluteString) }
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String { open(id) }
            }
            .task { await app.indexDownloads() }
    }

    private func open(_ text: String) {
        guard let link = LinkDestination(text) else { return }
        Task { await app.perform(.link(link)) }
    }
}

/// Apart from RootView, so a song change re-runs this rather than the whole tab tree.
private struct FollowPlayer: ViewModifier {
    private nonisolated enum Palette: Equatable {
        case hidden
        case visible(String?, fetch: Bool)
    }

    private nonisolated struct LibraryKey: Equatable {
        let generation: Int
        let revision: Int
        let trackID: String
    }

    @Environment(AppModel.self) private var app
    @Environment(\.isBackgrounded) private var isBackgrounded

    func body(content: Content) -> some View {
        let story = app.player.isPlayingStorySoundtrack
        let needsArtworkFetch = app.nowPlayingShown || app.usesArtworkAccent
        let palette: Palette = isBackgrounded || story ? .hidden : .visible(app.player.current?.thumbnail, fetch: needsArtworkFetch)
        let libraryKey: LibraryKey? = if !isBackgrounded, !story, app.isSignedIn,
            app.player.downloads.online != false, !app.player.downloads.constrained,
            let track = app.player.current, !track.isEpisode, !track.isUpload
        {
            LibraryKey(generation: app.accountGeneration, revision: app.player.libraryRevision, trackID: track.id)
        } else {
            nil
        }
        content
            .onChange(of: story ? app.hasCurrent : app.player.current != nil, initial: true) { _, has in app.setHasCurrent(has) }
            .task(id: palette) {
                if case .visible(let url, let fetch) = palette { await app.followArtwork(of: url, fetch: fetch) }
            }
            // Runs in the foreground past skips so MiniPlayer and list menus keep Save to library
            .task(id: libraryKey) {
                guard libraryKey != nil else { return }
                await app.followSongLibrary(of: app.player.current)
            }
            .onChange(of: app.player.libraryRevision) { app.libraryChanged() }
            .onChange(of: app.isTransferring) { _, active in app.keepTransferring(active) }
    }
}

/// Apart from RootView, so an appearance change re-runs this rather than the whole tab tree.
private struct FollowAppearance: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.onChange(of: colorScheme, initial: true) {
            if app.appearance != colorScheme { app.appearance = colorScheme }
        }
    }
}

/// The Duo's side column, the system's bar there
private struct TabLabel: View {
    let tab: AppTab
    let selected: Bool

    var body: some View {
        Label {
            Text(plain: tab.title)
        } icon: {
            Image(icon: tab.icon(selected: selected))
        }
    }
}

/// Each with the toast over it, since a sheet covers the tabs' own.
struct SheetContent: View {
    let sheet: AppSheet

    @Environment(AppModel.self) private var app

    var body: some View {
        Group {
            switch sheet {
            case .nowPlaying:
                NowPlayingScreen()
            case .recogniseSong:
                RecogniseScreen()
            case .jam:
                JamSheet()
            case .joinJam(let invite):
                JamSheet(invite: invite)
            case .settings:
                SettingsScreen()
            case .signIn:
                SignInScreen(site: .google) { cookies in
                    app.player.leaveJam()
                    // Adding a second account switches to it
                    if app.isSignedIn { app.player.setPaused(true) }
                    // Under the account they were made in
                    await app.sendHeldEdits()
                    try await GoogleAuth.shared.signIn(cookies: cookies)
                    Task { await app.accountChanged() }
                }
            case .spotifySignIn:
                SignInScreen(site: .spotify) { cookie in
                    try await MotionArtwork.shared.signInToSpotify(cookie: cookie)
                    app.player.refreshMotion()
                }
            case .addToPlaylist(let tracks):
                PlaylistPickerSheet(tracks: tracks)
            case .credits(let track):
                CreditsSheet(track: track)
            case .versions(let track):
                VersionsSheet(track: track)
            case .sleepTimer:
                SleepTimerSheet()
            case .automix:
                AutomixSheet()
            case .moveToFolder(let card):
                FolderPickerSheet(card: card)
            case .fillFolder(let id):
                FolderFillSheet(id: id)
            case .importPlaylist(let file):
                PlaylistImportSheet(file: file)
            case .importFromService(let spotify):
                ServiceImportSheet(spotify: spotify)
            case .importHistory(let request):
                HistoryImportSheet(request: request)
            case .addFiles(let picked):
                FileImportSheet(picked: picked)
            case .whatsNew(let version, let notes):
                WhatsNewSheet(version: version, notes: notes)
            }
        }
        .overlay(alignment: .bottom) { ToastView() }
        .cappedTypeSize()
    }
}
