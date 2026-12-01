import SwiftUI
import YTMCore

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Namespace private var transition

    var body: some View {
        @Bindable var app = app
        TabView(selection: $app.tab) {
            Tab(value: AppTab.home) {
                TabRoot(tab: .home) { PageScreen(route: .home) }
            } label: {
                TabLabel(title: "Home", icon: app.tab == .home ? .home : .homeOutline)
            }
            Tab(value: AppTab.explore) {
                TabRoot(tab: .explore) { PageScreen(route: .explore) }
            } label: {
                TabLabel(title: "Explore", icon: .explore)
            }
            Tab(value: AppTab.library) {
                TabRoot(tab: .library) { LibraryScreen() }
            } label: {
                TabLabel(title: "Library", icon: .library)
            }
            Tab(value: AppTab.history) {
                TabRoot(tab: .history) { HistoryScreen() }
            } label: {
                TabLabel(title: "History", icon: .history)
            }
            Tab(value: AppTab.search, role: .search) {
                TabRoot(tab: .search) { SearchScreen() }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .modifier(MiniPlayerAccessory(transition: transition))
        .sheet(item: presented { $0 != .nowPlaying }) { sheet in
            SheetContent(sheet: sheet, transition: transition)
        }
        // Full screen rather than a sheet, so a swipe down is the zoom's own close, not a slide away then a zoom.
        .fullScreenCover(item: presented { $0 == .nowPlaying }) { sheet in
            SheetContent(sheet: sheet, transition: transition)
        }
        .environment(\.theme, app.theme)
        .preferredColorScheme(app.theme.preferredScheme)
        .tint(app.theme.accent)
        .task { await app.followTheme() }
        .task { await app.followMirroredSettings() }
        // NSCache needn't let go of anything when memory runs short, so the artwork Back or a scroll would reuse goes.
        .task {
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didReceiveMemoryWarningNotification) {
                ImagePipeline.shared.purge(keeping: app.player.current?.thumbnail)
            }
        }
        .modifier(FollowPlayer())
        .modifier(FollowAppearance())
        .modifier(HingeCheck())
    }

    private func presented(_ shows: @escaping (AppSheet) -> Bool) -> Binding<AppSheet?> {
        Binding {
            app.sheet.flatMap { shows($0) ? $0 : nil }
        } set: { sheet in
            if sheet == nil, let current = app.sheet, shows(current) { app.sheet = nil }
        }
    }
}

/// Apart from RootView, so a song change re-runs this rather than the whole tab tree.
private struct FollowPlayer: ViewModifier {
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content
            .task(id: app.player.current?.thumbnail) { await app.followArtwork(of: app.player.current?.thumbnail) }
            .onChange(of: app.player.libraryRevision) { app.libraryChanged() }
            .onChange(of: app.player.downloads.isActive) { _, active in app.keepDownloading(active) }
    }
}

/// Apart from RootView, so a song change or search re-runs this rather than the whole tab tree
private struct MiniPlayerAccessory: ViewModifier {
    let transition: Namespace.ID

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        let player = MiniPlayer(transition: transition)
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: app.player.current != nil && !(app.tab == .search && app.isSearching)) {
                player
            }
        } else {
            // shortcut: iOS 26.0 can't hide it, so it stays while searching and empty while nothing plays, fine as the phone runs 27
            content.tabViewBottomAccessory { player }
        }
    }
}

/// Apart from RootView, so an appearance change re-runs this rather than the whole tab tree.
private struct FollowAppearance: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.onChange(of: colorScheme, initial: true) { app.appearance = colorScheme }
    }
}

private struct TabLabel: View {
    let title: LocalizedStringResource
    let icon: Icon

    var body: some View {
        Label {
            Text(plain: title)
        } icon: {
            Image(icon: icon)
        }
    }
}

/// Each with the toast over it, since a sheet covers the tabs' own.
private struct SheetContent: View {
    let sheet: AppSheet
    let transition: Namespace.ID

    @Environment(AppModel.self) private var app

    var body: some View {
        Group {
            switch sheet {
            case .nowPlaying:
                NowPlayingScreen()
                    .navigationTransition(.zoom(sourceID: AppSheet.nowPlaying, in: transition))
            case .settings:
                SettingsScreen()
            case .signIn:
                SignInScreen(site: .google) { cookies in
                    try await GoogleAuth.shared.signIn(cookies: cookies)
                    Task { await app.accountChanged() }
                }
            case .spotifySignIn:
                SignInScreen(site: .spotify) { cookie in
                    try await MotionArtwork.shared.signInToSpotify(cookie: cookie)
                    app.player.refreshMotion()
                }
            case .addToPlaylist(let track):
                PlaylistPickerSheet(track: track)
            case .importPlaylist(let file):
                PlaylistImportSheet(file: file)
            case .importFromSpotify:
                SpotifyImportSheet()
            case .addFiles(let picked):
                FileImportSheet(picked: picked)
            }
        }
        .overlay(alignment: .bottom) { ToastView() }
        .cappedTypeSize()
    }
}
