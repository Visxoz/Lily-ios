import SwiftUI
import YTMCore

/// Shows the saved radar, reading due artists while open
struct ReleaseRadarScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if let page = app.releaseRadar?.page {
                PageContent(page: page, route: .releaseRadar)
            } else {
                PageStatus(phase: status, tint: Theme.routeTint(.releaseRadar))
            }
        }
        .navigationTitle("Release Radar")
        .toolbarTitleDisplayMode(.inline)
        .refreshable { await app.refreshReleaseRadar(manual: true) }
        // Again on each return, reading only artists still due
        .task(id: [app.accountGeneration, scenePhase == .background ? 0 : 1]) {
            guard scenePhase != .background else { return }
            await app.refreshReleaseRadar()
        }
    }

    private var status: PageStatus.Phase {
        if app.radarOffline {
            .failed(message: String(localized: "Release Radar couldn't reach YouTube.")) { Task { await app.refreshReleaseRadar(manual: true) } }
        } else if app.radarRead {
            .empty("No new releases from the artists you follow yet.")
        } else {
            .loading(.releaseRadar)
        }
    }
}
