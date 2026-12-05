import SwiftUI
import YTMCore

/// With its own mini player and tab bar, so the zoom sources never share an ID
struct TabRoot<Content: View>: View {
    let tab: AppTab
    let transition: Namespace.ID
    let content: Content

    @Environment(AppModel.self) private var app

    init(tab: AppTab, transition: Namespace.ID, @ViewBuilder content: () -> Content) {
        self.tab = tab
        self.transition = transition
        self.content = content()
    }

    var body: some View {
        @Bindable var navigation = app.navigation(for: tab)
        NavigationStack(path: $navigation.routes) {
            content
                .modifier(BarRoom(tab: tab))
                .toolbar {
                    // Search's sits beside its field, in a bar of its own.
                    if tab != .search {
                        ToolbarItem(placement: .topBarTrailing) { AccountButton() }
                    }
                }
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
                        default:
                            PageScreen(route: route)
                        }
                    }
                    .modifier(BarRoom(tab: tab))
                }
        }
        .environment(\.tabNavigation, navigation)
        .overlay(alignment: .bottom) { ToastView() }
        // Keeps the toast clear of the bar, the pages keep their own room
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                MiniPlayer(tab: tab, transition: transition)
                TabBar(tab: tab)
            }
        }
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
