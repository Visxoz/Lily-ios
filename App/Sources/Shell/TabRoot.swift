import SwiftUI
import YTMCore

/// With its own mini player and tab bar, so the zoom sources never share an ID
struct TabRoot<Content: View>: View {
    let tab: AppTab
    let transition: Namespace.ID
    let content: Content

    @Environment(AppModel.self) private var app
    /// Home's room where a display has no status bar above, kept clamped so other tabs never redraw
    @State private var topRoom: CGFloat = 0

    init(tab: AppTab, transition: Namespace.ID, @ViewBuilder content: () -> Content) {
        self.tab = tab
        self.transition = transition
        self.content = content()
    }

    var body: some View {
        @Bindable var navigation = app.navigation(for: tab)
        let home = tab == .home
        // Search has its own bar, and Home's greeting starts at the top
        let ownBar = home || tab == .search
        NavigationStack(path: $navigation.routes) {
            content
                .modifier(BarRoom(tab: tab))
                .toolbar {
                    // Search's sits beside its field, Home's beside its greeting
                    if !ownBar {
                        ToolbarItem(placement: .topBarTrailing) { AccountButton() }
                    }
                }
                .toolbarVisibility(ownBar ? .hidden : .automatic, for: .navigationBar)
                .overlay(alignment: .topTrailing) {
                    if home {
                        AccountButton(inline: true)
                            .padding(.trailing, Metrics.pagePadding)
                            // Read first, as the toolbar's was
                            .accessibilitySortPriority(1)
                    }
                }
                // Outside the overlay, so the button moves down too
                .safeAreaPadding(.top, topRoom)
                .navigationDestination(for: Route.self) { route in
                    Group {
                        switch route {
                        case .downloads:
                            DownloadsScreen()
                        case .yourFiles:
                            YourFilesScreen()
                        case .releaseRadar:
                            ReleaseRadarScreen()
                        case .replay:
                            ReplayScreen()
                        case .folder(let id):
                            FolderScreen(id: id)
                        case .localPlaylist(let id):
                            LocalPlaylistScreen(id: id)
                        default:
                            PageScreen(route: route)
                        }
                    }
                    .modifier(BarRoom(tab: tab))
                }
        }
        .onGeometryChange(for: CGFloat.self) { [home] in
            home ? max(0, Metrics.pagePadding - $0.safeAreaInsets.top) : 0
        } action: { topRoom = $0 }
        .environment(\.tabNavigation, navigation)
        .overlay(alignment: .bottom) { ToastView() }
        // Keeps the toast clear of the bar, the pages keep their own room
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                MiniPlayer(tab: tab, transition: transition)
                TabBar(tab: tab)
            }
        }
        .modifier(UnderNowPlaying())
    }
}

/// iOS may keep drawing the tab under Now Playing, so its clocks rest, a view of its own so only this redraws
private struct UnderNowPlaying: ViewModifier {
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content.environment(\.offPage, app.nowPlayingShown)
    }
}

/// The stack's inset doesn't reach the pages' scroll views, so each page keeps the bar's and mini player's room
/// itself, or its last rows sit under them out of reach
private struct BarRoom: ViewModifier {
    let tab: AppTab

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        let player = MiniPlayer.shown(on: tab, in: app) ? MiniPlayer.room : 0
        let bar = TabBar.shown(on: tab, in: app) ? TabBar.height : 0
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: player + bar)
            }
            // Per page, as a pushed page would bring the system's back
            .toolbarVisibility(app.hasHinge ? .automatic : .hidden, for: .tabBar)
    }
}
