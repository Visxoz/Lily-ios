import AppIntents
import SwiftUI
import WidgetKit

@main
struct LilyWidgets: WidgetBundle {
    var body: some Widget {
        NowPlayingWidget()
        PlayPauseControl()
        SearchControl()
        NextSongControl()
        DownloadsControl()
    }
}

struct PlayPauseControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        // A button not a toggle, so its intent needs no parameter
        StaticControlConfiguration(kind: NowPlayingSnapshot.playPauseKind, provider: PlayingProvider()) { playing in
            ControlWidgetButton(action: PlayPauseIntent()) {
                if playing {
                    Label("Pause", systemImage: "pause.fill")
                } else {
                    Label("Play", systemImage: "play.fill")
                }
            }
        }
        .displayName("Play or Pause")
        .description("Plays or pauses the song in Lily.")
    }
}

/// Read only when the app asks, as the play state flips
nonisolated struct PlayingProvider: ControlValueProvider {
    var previewValue: Bool { false }

    func currentValue() async throws -> Bool {
        NowPlayingSnapshot.saved?.isPlaying ?? false
    }
}

struct SearchControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "Search") {
            ControlWidgetButton(action: OpenSearchIntent()) {
                Label("Search Lily", systemImage: "magnifyingglass")
            }
        }
        .displayName("Search")
        .description("Opens search in Lily.")
    }
}

struct NextSongControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "NextSong") {
            ControlWidgetButton(action: NextSongIntent()) {
                Label("Next song", systemImage: "forward.fill")
            }
        }
        .displayName("Next song")
        .description("Skips to the next song in Lily.")
    }
}

struct DownloadsControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "Downloads") {
            ControlWidgetButton(action: OpenDownloadsIntent()) {
                Label("Downloads", systemImage: "arrow.down.circle")
            }
        }
        .displayName("Downloads")
        .description("Opens your downloads in Lily.")
    }
}
