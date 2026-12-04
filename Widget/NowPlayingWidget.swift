import AppIntents
import SwiftUI
import UIKit
import WidgetKit

@main
struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: NowPlayingSnapshot.kind, provider: NowPlayingProvider()) { entry in
            NowPlayingView(entry: entry)
        }
        .configurationDisplayName("Now Playing")
        .description("The song playing in Lily, with its controls.")
        .supportedFamilies([.systemSmall, .systemMedium])
        // The small one's artwork fills it, in every look
        .contentMarginsDisabled()
    }
}

nonisolated struct NowPlayingEntry: TimelineEntry {
    let date = Date.now
    var song: NowPlayingSnapshot?
    var artwork: UIImage?
}

/// Read only when the app asks for a reload, so the widget runs nothing between songs
nonisolated struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry { NowPlayingEntry() }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(entry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        completion(Timeline(entries: [entry()], policy: .never))
    }

    private func entry() -> NowPlayingEntry {
        guard let folder = NowPlayingSnapshot.folder,
              let data = try? Data(contentsOf: folder.appending(path: NowPlayingSnapshot.file)),
              let song = try? JSONDecoder().decode(NowPlayingSnapshot.self, from: data)
        else { return NowPlayingEntry() }
        let artwork = song.artwork.flatMap { UIImage(contentsOfFile: folder.appending(path: $0).path(percentEncoded: false)) }
        return NowPlayingEntry(song: song, artwork: artwork)
    }
}

struct NowPlayingView: View {
    let entry: NowPlayingEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetContentMargins) private var margins

    var body: some View {
        content.containerBackground(.fill.tertiary, for: .widget)
    }

    @ViewBuilder private var content: some View {
        if let song = entry.song {
            if family == .systemSmall {
                artwork
                    .overlay(alignment: .bottomTrailing) { playPause(song).padding(10) }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(song.title + ", " + song.artist)
            } else {
                HStack(spacing: 14) {
                    artwork
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(.rect(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title).font(.headline)
                        Text(song.artist).font(.subheadline).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        HStack {
                            Button(intent: PreviousSongIntent()) { Label("Previous song", systemImage: "backward.fill") }
                            Spacer(minLength: 0)
                            playPause(song)
                            Spacer(minLength: 0)
                            Button(intent: NextSongIntent()) { Label("Next song", systemImage: "forward.fill") }
                        }
                        .labelStyle(.iconOnly)
                        .font(.title3)
                    }
                    .lineLimit(1)
                }
                .padding(margins)
            }
        } else {
            VStack(spacing: 6) {
                Image(systemName: "music.note").font(.title)
                Text("Not playing").font(.subheadline)
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Filling its frame, or a note where the song has none yet
    private var artwork: some View {
        Color.clear.overlay {
            if let image = entry.artwork {
                Image(uiImage: image)
                    .resizable()
                    .widgetAccentedRenderingMode(.accentedDesaturated)
                    .scaledToFill()
            } else {
                Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.secondary)
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }

    private func playPause(_ song: NowPlayingSnapshot) -> some View {
        Group {
            if song.isPlaying {
                Button(intent: PauseIntent()) { Label("Pause", systemImage: "pause.fill").invalidatableContent() }
            } else {
                Button(intent: PlayIntent()) { Label("Play", systemImage: "play.fill").invalidatableContent() }
            }
        }
        .labelStyle(.iconOnly)
        .font(.title3)
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
    }
}
