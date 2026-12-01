import SwiftUI
import YTMCore

/// With its own mini player, as the tab bar accessory is too short to reach, so the zoom sources never share an ID
struct TabRoot<Content: View>: View {
    let tab: AppTab
    let transition: Namespace.ID
    let content: Content

    @Environment(AppModel.self) private var app
    /// A tab bar runs along the foot, rather than down the Duo's side
    @State private var barBelow = false

    init(tab: AppTab, transition: Namespace.ID, @ViewBuilder content: () -> Content) {
        self.tab = tab
        self.transition = transition
        self.content = content()
    }

    var body: some View {
        @Bindable var navigation = app.navigation(for: tab)
        NavigationStack(path: $navigation.routes) {
            content
                .modifier(MiniPlayerRoom(tab: tab))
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
                        default:
                            PageScreen(route: route)
                        }
                    }
                    .modifier(MiniPlayerRoom(tab: tab))
                }
        }
        .environment(\.tabNavigation, navigation)
        .overlay(alignment: .bottom) { ToastView() }
        // Keeps the toast clear of the capsule, the pages keep their own room
        .safeAreaInset(edge: .bottom) {
            MiniPlayer(tab: tab, transition: transition, barBelow: barBelow)
        }
        // Outside the capsule's inset, so only a bottom bar's height lifts it past the home indicator's
        .onGeometryChange(for: Bool.self) { $0.safeAreaInsets.bottom > 60 } action: { barBelow = $0 }
    }
}

/// The stack's inset doesn't reach the pages' scroll views, so each page keeps the mini player's room itself, or its
/// last rows sit under it out of reach
private struct MiniPlayerRoom: ViewModifier {
    let tab: AppTab

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear.frame(height: MiniPlayer.shown(on: tab, in: app) ? MiniPlayer.room : 0)
        }
    }
}
