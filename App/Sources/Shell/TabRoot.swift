import SwiftUI
import YTMCore

/// A tab's own stack of pages, the system keeping their last rows clear of the mini player
struct TabRoot<Content: View>: View {
    let tab: AppTab
    let content: Content

    @Environment(AppModel.self) private var app

    init(tab: AppTab, @ViewBuilder content: () -> Content) {
        self.tab = tab
        self.content = content()
    }

    var body: some View {
        @Bindable var navigation = app.navigation(for: tab)
        NavigationStack(path: $navigation.routes) {
            content
                .toolbar {
                    // Search's sits beside its field, in a bar of its own.
                    if tab != .search {
                        ToolbarItem(placement: .topBarTrailing) { AccountButton() }
                    }
                }
                .navigationDestination(for: Route.self) { route in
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
        }
        .overlay(alignment: .bottom) { ToastView() }
    }
}
