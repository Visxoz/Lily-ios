import SwiftUI
import YTMCore

/// The only thing that sets the idle timer, so it can't be left off by something else
struct KeepScreenOn: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.onChange(of: awake, initial: true) { UIApplication.shared.isIdleTimerDisabled = $1 }
    }

    /// Mirrored setting read last, so unrelated settings edits never wake this
    private var awake: Bool {
        guard scenePhase == .active, !app.player.savingPower else { return false }
        if app.storyRunning { return true }
        guard app.player.isPlaying, app.nowPlayingShown else { return false }
        return switch app.keepScreenOn {
        case .never: false
        case .player: !app.lyricsShown
        case .lyrics: app.lyricsShown
        case .both: true
        }
    }
}
