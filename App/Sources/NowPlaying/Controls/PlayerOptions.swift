import SwiftUI
import YTMCore

extension PlayerAction {
    var name: String {
        switch self {
        case .sleepTimer: String(localized: "Sleep timer")
        case .airPlay: "AirPlay"
        case .lyrics: String(localized: PanelTab.lyricsTitle(episode: false))
        case .upNext: String(localized: "Up next")
        case .saveToPlaylist: String(localized: "Save to playlist")
        case .pin: String(localized: "Pin to library")
        case .bestPart: String(localized: "Best part")
        case .goToArtist: String(localized: "Go to artist")
        case .goToAlbum: String(localized: "Go to album")
        case .copyLink: String(localized: "Copy link")
        case .share: String(localized: "Share")
        case .block: String(localized: "Block artist")
        }
    }

    /// Lyrics open an episode's chapters
    func name(for track: Track) -> String {
        self == .lyrics ? String(localized: PanelTab.lyricsTitle(episode: track.isEpisode)) : name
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
                    // A full row has no room for the whole badge
                    QualityBadge(stream: stream, compact: app.playerButtons.count == Settings.maxPlayerButtons)
                }
                Spacer()
                ForEach(PlayerAction.allCases.filter(app.playerButtons.contains), id: \.self) { button($0) }
            }
            // Even with no buttons, so the controls above stay put
            .frame(minHeight: 44)
        }
    }

    @ViewBuilder
    private func button(_ action: PlayerAction) -> some View {
        switch action {
        case .sleepTimer: SleepTimerMenu()
        case .airPlay: AirPlayButton()
        case .lyrics: plain(.lyrics, action) { open(.lyrics) }
        case .upNext: plain(.queue, action) { open(.upNext) }
        // Dimmed, not hidden, so signing in doesn't shift the row
        case .saveToPlaylist: plain(.saveToPlaylist, action) { app.addToPlaylist(track) }.disabled(!app.isSignedIn)
        case .pin:
            let card = Card(song: track)
            IconButton(icon: .pin, size: 44, iconSize: 22, active: app.isPinned(card)) { app.togglePin(card) }
                .disabled(!app.canPin)
                .accessibilityLabel(app.pinTitle(card))
        case .bestPart: BestPartButton()
        case .goToArtist: plain(.account, action) { app.openArtist(of: track) }.disabled(track.firstArtistId == nil)
        case .goToAlbum: plain(.album, action) { app.openAlbum(of: track) }.disabled(track.album == nil)
        case .copyLink: plain(.link, action) { app.copyLink(track.link) }
        case .share: plain(.share, action) { app.share(track.link, title: track.title) }
        case .block:
            let artist = track.artists.first
            IconButton(icon: .block, size: 44, iconSize: 22, active: artist.map(app.isBlocked) ?? false) {
                if let artist { app.toggleBlock(artist) }
            }
            .disabled(artist == nil)
            .accessibilityLabel(artist.map(app.blockTitle) ?? action.name)
        }
    }

    private func plain(_ icon: Icon, _ action: PlayerAction, run: @escaping () -> Void) -> some View {
        IconButton(icon: icon, size: 44, iconSize: 22, action: run)
            .accessibilityLabel(action.name(for: track))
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
