import SwiftUI
import YTMCore

struct HistoryScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if app.isSignedIn && app.youtubeHistory {
            PageScreen(route: .history)
        } else {
            LocalHistoryScreen()
        }
    }
}

private struct LocalHistoryScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.offPage) private var offPage
    /// Held while off-page so background or off-tab plays don't rebuild the list until return
    @State private var shown: Page?

    var body: some View {
        let page = offPage ? shown : app.history.page
        Group {
            if let page {
                PageContent(page: page, route: .history)
                    .modifier(RowSearchField(route: .history))
            } else {
                PageStatus(phase: .empty("Songs you play will show up here."), tint: Theme.routeTint(.history))
            }
        }
        .onChange(of: page, initial: true) { _, next in
            if shown != next { shown = next }
        }
    }
}

/// Where History's rows come from, which their menus remove plays from
enum HistoryRows {
    /// The phone's own history
    case local
    /// YouTube's, on this page
    case youtube(PageModel)
}

extension EnvironmentValues {
    /// Set on History's rows alone
    @Entry var historyRows: HistoryRows?
}

/// History's Remove from history item
struct HistoryItem: View {
    let track: Track

    @Environment(AppModel.self) private var app
    @Environment(\.historyRows) private var rows

    var body: some View {
        switch rows {
        case .local:
            Button("Remove from history") { app.removeFromLocalHistory(track) }
        case .youtube(let model) where track.historyToken != nil:
            Button("Remove from history") { app.removeFromYouTubeHistory(track, in: model) }
        default:
            EmptyView()
        }
    }
}
