import SwiftUI
import YTMCore

extension PlayerAction {
    var name: String {
        switch self {
        case .sleepTimer: "Sleep timer"
        case .airPlay: "AirPlay"
        case .lyrics: "Lyrics"
        case .upNext: "Up next"
        case .saveToPlaylist: "Save to playlist"
        case .pin: "Pin to library"
        case .bestPart: "Best part"
        }
    }
}

struct PlayerOptions: View {
    let track: Track
    let open: (PanelTab) -> Void

    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 4) {
            VolumeControl()
            HStack(spacing: 4) {
                if let stream = app.player.stream {
                    // A full row has no room for the whole badge.
                    QualityBadge(stream: stream, compact: app.playerButtons.count == Settings.maxPlayerButtons)
                }
                Spacer()
                ForEach(PlayerAction.allCases.filter(app.playerButtons.contains), id: \.self) { button($0) }
            }
            // Even with no buttons, so the controls above stay put.
            .frame(minHeight: 44)
        }
    }

    @ViewBuilder
    private func button(_ action: PlayerAction) -> some View {
        switch action {
        case .sleepTimer: SleepTimerMenu()
        case .airPlay: AirPlayButton()
        case .lyrics: opener(.lyrics, icon: .lyrics, action: action)
        case .upNext: opener(.upNext, icon: .queue, action: action)
        case .saveToPlaylist:
            IconButton(icon: .saveToPlaylist, size: 44, iconSize: 22) { app.addToPlaylist(track) }
                // Dimmed, not hidden, so signing in doesn't shift the row.
                .disabled(!app.isSignedIn)
                .accessibilityLabel(action.name)
        case .pin:
            let card = Card(song: track)
            IconButton(icon: .pin, size: 44, iconSize: 22, active: app.isPinned(card)) { app.togglePin(card) }
                .disabled(!app.canPin)
                .accessibilityLabel(app.pinTitle(card))
        case .bestPart: BestPartButton()
        }
    }

    private func opener(_ tab: PanelTab, icon: Icon, action: PlayerAction) -> some View {
        IconButton(icon: icon, size: 44, iconSize: 22) { open(tab) }
            .accessibilityLabel(action.name)
    }
}

private struct VolumeControl: View {
    @Environment(AppModel.self) private var app
    @State private var volume = SystemVolume()

    var body: some View {
        let player = app.player
        let muted = app.settings.value.muted
        HStack(spacing: 8) {
            IconButton(icon: icon(muted: muted), size: 36, iconSize: 20) { player.toggleMute() }
                .accessibilityLabel(muted ? "Unmute" : "Mute")
            BarSlider(value: muted ? 0 : Double(volume.level), changed: setVolume, committed: setVolume)
                .accessibilityLabel("Volume")
                .background { SystemVolumeView(volume: volume).frame(width: 1, height: 1).accessibilityHidden(true) }
        }
    }

    private func icon(muted: Bool) -> Icon {
        if muted || volume.level == 0 { return .volumeOff }
        return volume.level < 0.5 ? .volumeLow : .volume
    }

    /// Moving the slider unmutes, as it would on a muted phone.
    private func setVolume(_ value: Double) {
        if app.settings.value.muted { app.player.toggleMute() }
        volume.set(Float(value))
    }
}
