import SwiftUI
import YTMCore

struct CompactControls: View {
    let track: Track

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                ArtworkView(url: track.thumbnail, size: 52)
                CompactTransport(playSize: 44) { TrackTitle(track: track, compact: true) }
            }
            MiniProgress()
        }
        .padding(.horizontal, NowPlayingScreen.padding)
        .padding(.vertical, 8)
    }
}

/// Equatable so switching panel tabs never redraws the artwork or controls
struct ArtworkPageView: View, Equatable {
    let track: Track
    let moves: Bool
    let stillHidden: Bool
    let peeks: Bool
    let open: (PanelTab) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.track == rhs.track && lhs.moves == rhs.moves && lhs.stillHidden == rhs.stillHidden && lhs.peeks == rhs.peeks
    }

    @Environment(AppModel.self) private var app

    var body: some View {
        // An episode has chapters instead, and a song without lyrics gets its room back
        let showsPeek = peeks && !track.isEpisode && !app.player.lyrics.isMissing
        VStack(spacing: 0) {
            LargeArtwork(track: track, moves: moves, stillHidden: stillHidden)
                .accessibilityAction(named: "Up next") { open(.upNext) }
                .padding(.vertical, 12)
                .padding(.horizontal, NowPlayingScreen.padding)
            NowPlayingControls(track: track, showsPeek: showsPeek, open: open)
                // Sized first, so the artwork takes only the room they leave
                .layoutPriority(1)
        }
        // Here, so the artwork grows as the row goes rather than jumping
        .animation(Theme.normal, value: showsPeek)
    }
}

struct NowPlayingControls: View {
    let track: Track
    let showsPeek: Bool
    let open: (PanelTab) -> Void

    var body: some View {
        VStack(spacing: 0) {
            TrackTitle(track: track, compact: false)
            if showsPeek {
                // By song, so the last one's line never shows over this one's lyrics
                LyricPeek { open(.lyrics) }
                    .id(track.id)
            }
            Scrubber()
                // The line's row already keeps it clear of the title
                .padding(.top, showsPeek ? 4 : 12)
            TransportControls()
            PlayerOptions(track: track, open: open)
        }
        .padding(.horizontal, NowPlayingScreen.padding)
    }
}
