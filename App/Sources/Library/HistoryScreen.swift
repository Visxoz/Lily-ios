import SwiftUI
import YTMCore

struct HistoryScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if app.isSignedIn && app.settings.value.youtubeHistory {
            PageScreen(route: .history)
        } else {
            LocalHistoryScreen()
        }
    }
}

private struct LocalHistoryScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if let page = app.history.page {
            PageContent(page: page, route: .history)
        } else {
            PageStatus(phase: .empty("Songs you play will show up here."), tint: Theme.routeTint(.history))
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

/// History's Remove from history item, on YouTube's rows only those carrying a token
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
