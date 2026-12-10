import SwiftUI

/// The session is saved as the app leaves the screen, which on a phone may be the last chance.
@main
struct LilyApp: App {
    private let app = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    /// Starts here rather than once the window shows, so Home's feed, which YouTube takes most of a second to build, is
    /// asked for while it is made.
    init() {
        Task { [app] in await app.start() }
        CrashReports.start()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .cappedTypeSize()
        }
        // Initial, so a background launch by Siri isn't counted as on screen
        .onChange(of: scenePhase != .background, initial: true) { app.player.downloads.setOnScreen($1) }
        .onChange(of: scenePhase, initial: true) {
            app.lyricActivitySceneChanged($1)
            app.discordSceneChanged($1)
        }
        .onChange(of: scenePhase) { _, phase in
            app.hideArtwork(phase == .background)
            switch phase {
            case .background:
                app.player.persistSession()
                Task { await app.sendHistoryRemovals() }
                // Asked for on every exit, as the last background allowance may have run out.
                app.keepTransferring(app.isTransferring)
            case .active:
                app.player.downloads.resume()
                app.player.refreshAIArtistsIfDue()
                // Read again if the phone was locked at launch
                Task { await app.player.replay.load() }
                Task { await app.player.files.load() }
                Task { await app.player.loadEpisodes() }
                Task { await app.player.loadAutomix() }
                Task { await app.player.loadSegments() }
                Task { await app.player.loadVersionPicks() }
            default:
                break
            }
        }
    }
}
