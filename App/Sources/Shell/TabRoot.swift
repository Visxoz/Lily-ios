import SwiftUI
import YTMCore

/// With its own mini player and tab bar, so the zoom sources never share an ID
struct TabRoot<Content: View>: View {
    let tab: AppTab
    let transition: Namespace.ID
    let content: Content

    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Home's room where a display has no status bar above, kept clamped so other tabs never redraw
    @State private var topRoom: CGFloat = 0

    init(tab: AppTab, transition: Namespace.ID, @ViewBuilder content: () -> Content) {
        self.tab = tab
        self.transition = transition
        self.content = content()
    }

    var body: some View {
        let navigation = app.navigation(for: tab)
        let home = tab == .home
        // Search has its own bar, and Home's greeting starts at the top
        let ownBar = home || tab == .search
        // The rail and docked player sit beside the pages, not over them, and the rail holds the account button
        let rail = TabBar.isRail(sizeClass)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if rail { TabBar(tab: tab, rail: true) }
                stack(navigation: navigation, home: home, ownBar: ownBar, rail: rail)
            }
            if rail { MiniPlayer(tab: tab, transition: transition, docked: true) }
        }
        .modifier(UnderNowPlaying(tab: tab))
    }

    private func stack(navigation: TabNavigation, home: Bool, ownBar: Bool, rail: Bool) -> some View {
        @Bindable var navigation = navigation
        return NavigationStack(path: $navigation.routes) {
            content
                .modifier(BarRoom(tab: tab))
                .toolbar {
                    // Search's sits beside its field, Home's beside its greeting, an iPad's in its rail
                    if !ownBar, !rail {
                        ToolbarItem(placement: .topBarTrailing) { AccountButton() }
                    }
                }
                .toolbarVisibility(ownBar ? .hidden : .automatic, for: .navigationBar)
                .overlay(alignment: .topTrailing) {
                    if home, !rail {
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
        .modifier(HomeTopRoom(active: home, topRoom: $topRoom))
        .environment(\.tabNavigation, navigation)
        .overlay(alignment: .bottom) { ToastView() }
        // Keeps the toast clear of the bar, the pages keep their own room
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !rail {
                VStack(spacing: 0) {
                    // Stays above the tab bar while rising out of and dropping into its row
                    MiniPlayer(tab: tab, transition: transition)
                        .zIndex(1)
                    TabBar(tab: tab)
                }
            }
        }
    }
}

/// Watches safe area only on Home, avoiding 4 idle geometry observers on the other tabs
private struct HomeTopRoom: ViewModifier {
    let active: Bool
    @Binding var topRoom: CGFloat

    func body(content: Content) -> some View {
        if active {
            content.onGeometryChange(for: CGFloat.self) {
                max(0, Metrics.pagePadding - $0.safeAreaInsets.top)
            } action: { topRoom = $0 }
        } else {
            content
        }
    }
}

/// Pauses tab clocks under Now Playing, Replay Story, full compact sheets, on inactive tabs and while backgrounded
private struct UnderNowPlaying: ViewModifier {
    let tab: AppTab

    @Environment(AppModel.self) private var app
    @Environment(\.isBackgrounded) private var isBackgrounded
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        let off = isBackgrounded || app.tab != tab || app.nowPlayingShown || app.storyShown
            || (sizeClass == .compact && app.sheet?.coversCompactScreen == true)
        content.environment(\.offPage, off)
    }
}

/// The stack's inset doesn't reach the pages' scroll views, so each page keeps the bar's and mini player's room
/// itself, or its last rows sit under them out of reach
private struct BarRoom: ViewModifier {
    let tab: AppTab

    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        let player = MiniPlayer.shown(on: tab, in: app) ? MiniPlayer.room : 0
        let bar = TabBar.shown(on: tab, in: app) ? TabBar.height : 0
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // Beside a rail nothing floats over the page
                Color.clear.frame(height: TabBar.isRail(sizeClass) ? 0 : player + bar)
            }
            // Per page, as a pushed page would bring the system's back
            .toolbarVisibility(app.hasHinge ? .automatic : .hidden, for: .tabBar)
    }
}
