import SwiftUI
import YTMCore

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Namespace private var transition

    var body: some View {
        @Bindable var app = app
        TabView(selection: $app.tab) {
            Tab(value: AppTab.home) {
                TabRoot(tab: .home, transition: transition) { PageScreen(route: .home) }
            } label: {
                TabLabel(title: "Home", icon: app.tab == .home ? .home : .homeOutline)
            }
            Tab(value: AppTab.explore) {
                TabRoot(tab: .explore, transition: transition) { PageScreen(route: .explore) }
            } label: {
                TabLabel(title: "Explore", icon: .explore)
            }
            Tab(value: AppTab.library) {
                TabRoot(tab: .library, transition: transition) { LibraryScreen() }
            } label: {
                TabLabel(title: "Library", icon: .library)
            }
            Tab(value: AppTab.history) {
                TabRoot(tab: .history, transition: transition) { HistoryScreen() }
            } label: {
                TabLabel(title: "History", icon: .history)
            }
            Tab(value: AppTab.search, role: .search) {
                TabRoot(tab: .search, transition: transition) { SearchScreen() }
            }
        }
        .modifier(MinimisingTabBar())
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

/// Minimises on scrolling down and restores once a scroll settles, apart from RootView so a settling scroll re-runs
/// this rather than the whole tab tree
private struct MinimisingTabBar: ViewModifier {
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        // shortcut: iOS 27.2 restores only on scrolling up, so it's held at never a moment after each scroll, drop
        // once iOS restores a settled bar itself
        content.tabBarMinimizeBehavior(app.tabBarHeld ? .never : .onScrollDown)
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
                    .navigationTransition(.zoom(sourceID: app.tab, in: transition))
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
