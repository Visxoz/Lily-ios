import SwiftUI
import YTMCore

/// Built from what the phone holds, so it opens offline.
struct DownloadsScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        // One view, so the task doesn't run again when the first saved song swaps the branch
        ZStack {
            if let page = app.player.downloads.page {
                PageContent(page: page, route: .downloads)
            } else {
                PageStatus(phase: .empty("Songs, albums and playlists you download show up here."), tint: Theme.routeTint(.downloads))
                    .navigationTitle("Downloads")
            }
        }
        .task { await app.player.downloads.refreshSaved() }
    }
}
