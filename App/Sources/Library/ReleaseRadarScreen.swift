import SwiftUI
import YTMCore

/// Shows the saved radar, reading due artists while open
struct ReleaseRadarScreen: View {
    private static let replaySongs = 300

    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var radar: ReleaseRadar?
    /// Account the shown radar is for
    @State private var shownFor: Int?
    @State private var read = false
    @State private var offline = false
    /// Account being read, so a refresh meanwhile reads nothing twice
    @State private var reading: Int?

    var body: some View {
        Group {
            if let page = radar?.page {
                PageContent(page: page, route: .releaseRadar)
            } else {
                PageStatus(phase: status, tint: Theme.routeTint(.releaseRadar))
            }
        }
        .navigationTitle("Release Radar")
        .toolbarTitleDisplayMode(.inline)
        .refreshable { await refresh() }
        // Again on each return, reading only artists still due
        .task(id: [app.accountGeneration, scenePhase == .background ? 0 : 1]) {
            let generation = app.accountGeneration
            guard generation > 0, scenePhase != .background else { return }
            if shownFor != generation {
                radar = nil
                read = false
                offline = false
                let saved = await app.api.savedReleaseRadar()
                guard generation == app.accountGeneration else { return }
                radar = saved
                shownFor = generation
            }
            await refresh()
        }
    }

    private var status: PageStatus.Phase {
        if offline {
            .failed(message: String(localized: "Release Radar couldn't reach YouTube.")) { Task { await refresh() } }
        } else if read {
            .empty("No new releases from the artists you follow yet.")
        } else {
            .loading(.releaseRadar)
        }
    }

    private func refresh() async {
        let generation = app.accountGeneration
        guard let radar, shownFor == generation, reading != generation else { return }
        reading = generation
        defer { if reading == generation { reading = nil } }
        let library = app.isSignedIn ? app.keptPage(.library)?.page : nil
        // Replay's most played after, so listening imported from elsewhere counts too
        let recent = app.history.history.heard
        await app.player.replay.load()
        let played = await offMain { [stats = app.player.replay.stats, top = Self.replaySongs] in stats.mostPlayed(top: top) }
        let ids = Set(recent.map(\.id))
        let heard = recent + played.filter { !ids.contains($0.id) }
        let fresh = await app.api.refreshReleaseRadar(radar, library: library, sorts: app.librarySorts, heard: heard, at: .now)
        guard generation == app.accountGeneration else { return }
        if fresh.radar != radar { app.api.saveReleaseRadar(fresh.radar) }
        self.radar = fresh.radar
        offline = fresh.offline
        read = true
    }
}
