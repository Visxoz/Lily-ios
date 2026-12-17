import SwiftUI
import YTMCore
import YTMPlayback

/// Built from what the phone holds, so it opens offline.
struct DownloadsScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.offPage) private var offPage
    /// Held while off-page so background downloads don't rebuild or re-sort the list until return
    @State private var shown: Page?

    var body: some View {
        let page = offPage ? shown : app.player.downloads.page
        // One view, so the task doesn't run again when the first saved song swaps the branch
        ZStack {
            if let page {
                // Songs lead only once there are some, else the first section is the download queue
                LocalSortedPage(
                    page: page, route: .downloads, usesDefaultLabel: false,
                    sortable: page.sections.first?.title == Downloads.songsTitle
                )
            } else {
                PageStatus(phase: .empty("Songs, albums and playlists you download show up here."), tint: Theme.routeTint(.downloads))
                    .navigationTitle("Downloads")
            }
        }
        .onChange(of: page, initial: true) { _, next in
            if shown != next { shown = next }
        }
        .task { await app.player.downloads.refreshSaved() }
    }
}
