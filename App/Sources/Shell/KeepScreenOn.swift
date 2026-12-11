import SwiftUI
import YTMCore

/// The only thing that sets the idle timer, so it can't be left off by something else
struct KeepScreenOn: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.onChange(of: awake, initial: true) { UIApplication.shared.isIdleTimerDisabled = $1 }
    }

    /// Settings read last, so most of the time this doesn't watch them at all
    private var awake: Bool {
        guard scenePhase == .active, app.player.isPlaying, !app.player.savingPower, app.nowPlayingShown else { return false }
        return switch app.settings.value.keepScreenOn {
        case .never: false
        case .player: !app.player.showsLyrics
        case .lyrics: app.player.showsLyrics
        case .both: true
        }
    }
}
