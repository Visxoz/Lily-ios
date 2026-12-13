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
        // An iPad's keyboard; UIKit lets a text field take a bare Space before a menu's shortcut does
        .commands {
            CommandMenu("Playback") {
                shortcut("Play or Pause", .playPause, .space, modifiers: [])
                shortcut("Next song", .next, .rightArrow)
                shortcut("Previous song", .previous, .leftArrow)
            }
            CommandGroup(after: .textEditing) { shortcut("Search", .search(""), "f") }
        }
        // Initial, so a background launch by Siri isn't counted as on screen
        .onChange(of: scenePhase != .background, initial: true) { app.player.downloads.setOnScreen($1) }
        .onChange(of: scenePhase, initial: true) { app.discordSceneChanged($1) }
        .onChange(of: scenePhase) { _, phase in
            app.hideArtwork(phase == .background)
            switch phase {
            case .background:
                app.player.persistSession()
                Task { await app.sendHeldEdits() }
                // Asked for on every exit, as the last background allowance may have run out.
                app.keepTransferring(app.isTransferring)
            case .active:
                app.player.downloads.resume()
                app.player.refreshAIArtistsIfDue()
                // Read again if the phone was locked at launch
                if !app.settings.isLoaded { Task { await app.loadSettings() } }
                Task { await app.player.replay.load() }
                Task { await app.player.files.load() }
                Task { await app.player.downloads.loadIndex() }
                Task { await app.player.loadEpisodes() }
                Task { await app.player.loadLyricsPicks() }
                Task { await app.player.loadAutomix() }
                Task { await app.player.loadSegments() }
                Task { await app.player.loadVersionPicks() }
            default:
                break
            }
        }
    }

    private func shortcut(_ title: LocalizedStringKey, _ action: AppAction, _ key: KeyEquivalent, modifiers: EventModifiers = .command) -> some View {
        Button(title) {
            Task { [app] in await app.performShowingRefusal(action) }
        }
        .keyboardShortcut(key, modifiers: modifiers)
    }
}
