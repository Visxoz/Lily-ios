import SwiftUI
import YTMCore

extension PlayerAction {
    var name: String {
        switch self {
        case .sleepTimer: String(localized: "Sleep timer")
        case .airPlay: "AirPlay"
        case .cast: String(localized: "Cast")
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
    @State private var showsStats = false

    var body: some View {
        VStack(spacing: 4) {
            VolumeControl()
            HStack(spacing: 4) {
                QualityBadgeButton(showsStats: $showsStats)
                Spacer()
                ForEach(PlayerAction.allCases.filter(app.playerButtons.contains), id: \.self) { button($0) }
            }
            // Even with no buttons, so the controls above stay put
            .frame(minHeight: 44)
            // On the row, so a song loading with no stream doesn't close it
            .sheet(isPresented: $showsStats) {
                StatsForNerdsSheet().sheetTheme(app.theme)
            }
        }
    }

    @ViewBuilder
    private func button(_ action: PlayerAction) -> some View {
        switch action {
        case .sleepTimer: SleepTimerMenu()
        case .airPlay: AirPlayButton()
        case .cast: CastButton()
        case .lyrics: plain(.lyrics, action) { open(.lyrics) }
        case .upNext: plain(.queue, action) { open(.upNext) }
        case .saveToPlaylist: plain(.saveToPlaylist, action) { app.addToPlaylist(track) }
        case .pin: PinActionButton(track: track)
        case .bestPart: BestPartButton()
        case .goToArtist:
            ArtistMenu(artists: track.linkedArtists, pick: app.open) { IconLabel(icon: .account, size: 44, iconSize: 22) }
                .buttonStyle(.icon)
                .accessibilityLabel(action.name)
        case .goToAlbum: plain(.album, action) { app.openAlbum(of: track) }.disabled(!track.mayHaveAlbum)
        case .copyLink: plain(.link, action) { app.copyLink(track.link) }
        case .share: plain(.share, action) { app.share(track.link, title: track.title) }
        case .block: BlockActionButton(track: track)
        }
    }

    private func plain(_ icon: Icon, _ action: PlayerAction, run: @escaping () -> Void) -> some View {
        IconButton(icon: icon, size: 44, iconSize: 22, action: run)
            .accessibilityLabel(action.name(for: track))
    }
}

/// Isolated so stream arrivals never redraw volume or sibling buttons
private struct QualityBadgeButton: View {
    @Binding var showsStats: Bool

    @Environment(AppModel.self) private var app

    var body: some View {
        if let stream = app.player.stream {
            Button { showsStats = true } label: {
                // Whole badge when it fits the row's real width, otherwise just the filled text
                ViewThatFits(in: .horizontal) {
                    QualityBadge(stream: stream)
                    QualityBadge(stream: stream, compact: true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScale(scale: 0.95))
            // Offered all the width the buttons leave, not half shared with the spacer
            .layoutPriority(1)
            .accessibilityHint("Shows stats for nerds")
        }
    }
}

private struct PinActionButton: View {
    let track: Track

    @Environment(AppModel.self) private var app

    var body: some View {
        let card = Card(song: track)
        IconButton(icon: .pin, size: 44, iconSize: 22, active: app.isPinned(card)) { app.togglePin(card) }
            .disabled(!app.canPin)
            .accessibilityLabel(app.pinTitle(card))
    }
}

private struct BlockActionButton: View {
    let track: Track

    @Environment(AppModel.self) private var app

    var body: some View {
        let blocked = track.artists.contains(where: app.isBlocked)
        if track.artists.count > 1 {
            Menu {
                ForEach(track.artists, id: \.self) { artist in
                    Button(app.blockTitle(artist)) { app.toggleBlock(artist) }
                }
            } label: {
                IconLabel(icon: .block, size: 44, iconSize: 22, active: blocked)
            }
            .accessibilityLabel(PlayerAction.block.name)
            .accessibilityAddTraits(blocked ? .isSelected : [])
        } else {
            let artist = track.artists.first
            IconButton(icon: .block, size: 44, iconSize: 22, active: blocked) {
                if let artist { app.toggleBlock(artist) }
            }
            .disabled(artist == nil)
            .accessibilityLabel(artist.map(app.blockTitle) ?? PlayerAction.block.name)
        }
    }
}

private struct VolumeControl: View {
    @Environment(AppModel.self) private var app
    @State private var volume = SystemVolume()
    /// Held locally while dragging Cast volume so `player.casting` doesn't invalidate peers at 120 Hz
    @State private var castDrag: Double?

    var body: some View {
        // The Cast device's own volume while casting
        let cast = app.player.casting?.volume
        let muted = castDrag == nil && (cast?.muted ?? app.muted)
        let level = castDrag ?? cast?.level ?? Double(volume.level)
        HStack(spacing: 8) {
            IconButton(icon: icon(muted: muted, level: level), size: 36, iconSize: 20) { toggleMute() }
                .accessibilityLabel(muted ? "Unmute" : "Mute")
            BarSlider(value: muted ? 0 : level, changed: { setVolume($0, committed: false) }, committed: { setVolume($0) })
                .accessibilityLabel("Volume")
                .background { SystemVolumeView(volume: volume).frame(width: 1, height: 1).accessibilityHidden(true) }
        }
        .onChange(of: app.player.casting?.device.id) { castDrag = nil }
    }

    private func icon(muted: Bool, level: Double) -> Icon {
        if muted || level == 0 { return .volumeOff }
        return level < 0.5 ? .volumeLow : .volume
    }

    private func toggleMute() {
        guard var cast = app.player.casting?.volume else { return app.player.toggleMute() }
        castDrag = nil
        cast.muted.toggle()
        app.player.setCastVolume(cast)
    }

    /// Moving the slider unmutes, as it would on a muted phone. A Cast device is sent the level once let go.
    private func setVolume(_ value: Double, committed: Bool = true) {
        if var cast = app.player.casting?.volume {
            if !committed {
                castDrag = value
                return
            }
            castDrag = nil
            cast.level = value
            cast.muted = false
            app.player.setCastVolume(cast)
            return
        }
        if app.muted { app.player.toggleMute() }
        volume.set(Float(value))
    }
}
