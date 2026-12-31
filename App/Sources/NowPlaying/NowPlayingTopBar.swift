import SwiftUI
import YTMCore
import YTMPlayback

/// Its menu skips rating, by the title, and queueing, no use for the playing song
struct NowPlayingTopBar: View {
    let track: Track?
    var overClip = false
    let open: (PanelTab) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    var body: some View {
        let colour = overClip ? .white : theme.text
        HStack {
            IconButton(icon: .close, size: 40, iconSize: 22, colour: colour) { dismiss() }
                .accessibilityLabel("Close")
            Spacer()
            jamButton(colour: colour)
            if let track { menu(for: track, colour: colour) }
        }
        .padding(.horizontal, NowPlayingScreen.padding - 8)
        .padding(.top, 12)
    }

    private func jamButton(colour: Color) -> some View {
        let jam = app.player.jam
        let waiting = jam?.pending.count ?? 0
        return IconButton(icon: .group, size: 40, iconSize: 22, colour: jam == nil ? colour : theme.accent) { app.present(.jam) }
            .accessibilityLabel("Jam")
            .accessibilityValue(Text(verbatim: waiting > 0 ? String(waiting) : ""))
            .overlay(alignment: .topTrailing) {
                if waiting > 0 {
                    Text(verbatim: String(waiting)).font(.system(size: 11, weight: .bold))
                        .foregroundStyle(theme.textInverse)
                        .frame(minWidth: 17, minHeight: 17).background(theme.text, in: Circle())
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }

    private func menu(for track: Track, colour: Color) -> some View {
        Menu {
            ForEach(PlayerAction.allCases.filter { !app.playerButtons.contains($0) }, id: \.self) { item($0, for: track) }
            LoopItems()
            TrackDownloadItem(track: track)
            ListenedItem(episode: track)
            SongLibraryItem(track: track)
            SongInfoItems(track: track)
            // Outside the actions, so a Block button on the player row leaves it here
            BlockSongItem(track: track)
            if !track.isEpisode {
                SongSpeedMenu()
            } else if track.showId != nil {
                EpisodeSpeedPicker()
            }
        } label: {
            IconLabel(icon: .more, size: 40, iconSize: 22, colour: colour)
        }
        .accessibilityLabel("More options")
    }

    @ViewBuilder
    private func item(_ action: PlayerAction, for track: Track) -> some View {
        switch action {
        case .sleepTimer: SleepTimerMenu(inMenu: true)
        // A menu can't hold a route picker
        case .airPlay: EmptyView()
        // Its device list can't open from a menu, but a cast whose button was taken off can still be stopped
        case .cast: StopCastItem()
        case .lyrics: Button(action.name(for: track)) { open(.lyrics) }
        case .upNext: Button(action.name) { open(.upNext) }
        case .saveToPlaylist: Button(action.name) { app.addToPlaylist(track) }
        case .pin: PinItem(card: Card(song: track))
        case .bestPart: BestPartButton(inMenu: true)
        case .goToArtist:
            if track.isEpisode {
                PodcastLink(episode: track)
            } else {
                ArtistMenu(artists: track.linkedArtists, pick: app.open) { Text(action.name) }
            }
        case .goToAlbum:
            if !track.isEpisode { Button(action.name) { app.openAlbum(of: track) }.disabled(!track.mayHaveAlbum) }
        case .copyLink: Button(action.name) { app.copyLink(track.link) }
        case .share: Button(action.name) { app.share(track.link, title: track.title) }
        case .block: BlockItem(artists: track.artists)
        }
    }
}

/// Isolated so Cast volume or state updates never redraw the top bar
private struct StopCastItem: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if let casting = app.player.casting {
            Button("Stop casting to \(casting.device.name)", role: .destructive) { app.player.stopCasting() }
        }
    }
}

/// Settings' own speed, kept for every song, none in a Jam or while casting, as those play at 1x
private struct SongSpeedMenu: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var settings = app.settings
        if app.player.jam == nil, app.player.casting == nil {
            Menu {
                Picker("Speed", selection: $settings.value.speed) {
                    ForEach(Settings.speeds, id: \.self) { Text(verbatim: title($0)).tag($0) }
                }
                Picker("Slowed and sped up", selection: $settings.value.speedPreset) {
                    Text(settings.value.keepsPitch || settings.value.speed == 1 ? "Off" : "Custom").tag(SpeedPreset?.none)
                    ForEach(SpeedPreset.allCases, id: \.self) { Text($0.name).tag(SpeedPreset?.some($0)) }
                }
            } label: {
                Text("Speed")
                Text(settings.value.speedPreset?.name ?? title(settings.value.speed))
            }
            .pickerStyle(.inline)
        }
    }

    private func title(_ speed: Double) -> String { speed.formatted() + "×" }
}

private struct EpisodeSpeedPicker: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let player = app.player
        Picker("Speed for this podcast", selection: Binding(get: { player.showSpeed }, set: { player.setShowSpeed($0) })) {
            Text("As in Settings").tag(Double?.none)
            ForEach(Settings.speeds, id: \.self) { Text(verbatim: $0.formatted() + "×").tag(Double?.some($0)) }
        }
        .pickerStyle(.menu)
    }
}

/// An A-B loop's edges at the playhead, none while casting as a receiver can't lap
private struct LoopItems: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let player = app.player
        if player.casting == nil, player.jam == nil {
            // The time isn't observed, so too short a loop is turned down on the tap rather than greyed out
            Section {
                Button("Set loop start") { player.setLoop(start: player.currentTime, end: player.loopEnd) }
                Button("Set loop end") { player.setLoop(start: player.loopStart, end: player.currentTime) }
                if player.loopStart != nil || player.loopEnd != nil {
                    Button("Clear loop", role: .destructive) { player.setLoop(start: nil, end: nil) }
                }
            }
        }
    }
}
