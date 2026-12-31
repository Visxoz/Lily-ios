import AppIntents
import ImageIO
import SwiftUI
import UIKit
import WidgetKit

struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: NowPlayingSnapshot.kind, provider: NowPlayingProvider()) { entry in
            NowPlayingView(entry: entry)
        }
        .configurationDisplayName("Now Playing")
        .description("The song playing in Lily, with its controls.")
        // Extra large is iPad's alone, laid out as medium is
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

nonisolated struct NowPlayingEntry: TimelineEntry {
    var date = Date.now
    var song: NowPlayingSnapshot?
    var artwork: UIImage?
}

/// Read only when the app asks for a reload, so the widget runs nothing between songs
nonisolated struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry { NowPlayingEntry() }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(entry(context.family))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let entry = entry(context.family)
        var entries = [entry]
        if let stopped = entry.song?.stopped {
            entries.append(NowPlayingEntry(date: stopped.at, song: stopped.song, artwork: entry.artwork))
        }
        completion(Timeline(entries: entries, policy: .never))
    }

    private func entry(_ family: WidgetFamily) -> NowPlayingEntry {
        guard let folder = NowPlayingSnapshot.folder, let song = NowPlayingSnapshot.saved else { return NowPlayingEntry() }
        // The Lock Screen ones show no art, so they don't decode it, and Home Screen sizes downsample via ImageIO
        let artwork = Self.artworkEdge(for: family).flatMap { edge in
            song.artwork.flatMap { Self.decodeArtwork(at: folder.appending(path: $0), maxPixelEdge: edge) }
        }
        return NowPlayingEntry(song: song, artwork: artwork)
    }

    private static func artworkEdge(for family: WidgetFamily) -> Int? {
        switch family {
        case .systemSmall: 144
        case .systemMedium: 420
        case .systemLarge, .systemExtraLarge: 512
        default: nil
        }
    }

    private static func decodeArtwork(at url: URL, maxPixelEdge: Int) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelEdge
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

extension NowPlayingSnapshot {
    /// What the app last wrote, stopped once its song is long over, nil while nothing is queued
    nonisolated static var saved: NowPlayingSnapshot? {
        guard let folder, let data = try? Data(contentsOf: folder.appending(path: file)),
              let song = try? JSONDecoder().decode(NowPlayingSnapshot.self, from: data) else { return nil }
        if let stopped = song.stopped, stopped.at < .now { return stopped.song }
        return song
    }

    /// Seen only if iOS ended the app mid-song, as the next song's reload replaces it
    nonisolated var stopped: (at: Date, song: NowPlayingSnapshot)? {
        guard isPlaying, playsOn != true, let timing, timing.paused == nil else { return nil }
        var song = self
        song.isPlaying = false
        song.timing?.paused = timing.end
        return (timing.end + 30, song)
    }
}

struct NowPlayingView: View {
    let entry: NowPlayingEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content.containerBackground(.fill.tertiary, for: .widget)
    }

    @ViewBuilder private var content: some View {
        if let song = entry.song {
            switch family {
            case .accessoryInline:
                Label(song.title, systemImage: song.isPlaying ? "play.fill" : "pause.fill")
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    if let timing = song.timing { progress(timing).progressViewStyle(.circular) }
                    playPause(song, circled: false).font(.title2)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 0) {
                    titles(song, font: .headline)
                    Spacer(minLength: 0)
                    bar(song)
                }
            case .systemSmall:
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        artwork
                            .frame(width: 44, height: 44)
                            .clipShape(.rect(cornerRadius: 8))
                        titles(song, font: .subheadline)
                    }
                    Spacer(minLength: 0)
                    controls(song)
                    Spacer(minLength: 0)
                    bar(song)
                }
            case .systemLarge:
                VStack(spacing: 14) {
                    cover
                    // Held at its natural height so the art takes only what's left
                    details(song).fixedSize(horizontal: false, vertical: true)
                }
            default:
                HStack(spacing: 14) {
                    cover
                    details(song)
                }
            }
        } else {
            switch family {
            case .accessoryInline:
                Label("Not playing", systemImage: "music.note")
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: "music.note").font(.title2)
                }
                .accessibilityElement()
                .accessibilityLabel("Not playing")
            default:
                VStack(spacing: 6) {
                    Image(systemName: "music.note").font(.title)
                    Text("Not playing").font(.subheadline)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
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
                Image(systemName: "music.note").font(family == .systemSmall ? .title3 : .largeTitle).foregroundStyle(.secondary)
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }

    private var cover: some View {
        artwork
            .aspectRatio(1, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 12))
    }

    private func details(_ song: NowPlayingSnapshot) -> some View {
        VStack(spacing: 0) {
            titles(song, font: .headline)
            Spacer(minLength: 0)
            controls(song)
            Spacer(minLength: 0)
            bar(song)
        }
    }

    private func titles(_ song: NowPlayingSnapshot, font: Font) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(song.title).font(font)
            Text(song.artist).font(.caption).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func controls(_ song: NowPlayingSnapshot) -> some View {
        HStack(spacing: 0) {
            skip(PreviousSongIntent(), "Previous song", symbol: "backward.fill", at: .leading)
            playPause(song, circled: true).font(.system(size: 46))
            skip(NextSongIntent(), "Next song", symbol: "forward.fill", at: .trailing)
        }
        .labelStyle(.iconOnly)
        .font(.title2)
        .buttonStyle(.plain)
    }

    /// Tappable across the row's side, however narrow the widget
    private func skip(_ intent: some AppIntent, _ title: LocalizedStringKey, symbol: String, at edge: Alignment) -> some View {
        Button(intent: intent) {
            Label(title, systemImage: symbol)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: edge)
                .contentShape(.rect)
        }
    }

    /// Circled on the Home Screen so a tint keeps the glyph's hole, bare on the Lock Screen inside the ring
    /// No invalidatableContent, with it a tap opened the app instead of running the intent
    @ViewBuilder private func playPause(_ song: NowPlayingSnapshot, circled: Bool) -> some View {
        let shape = circled ? ".circle.fill" : ".fill"
        if song.isPlaying {
            Button(intent: PauseIntent()) { Label("Pause", systemImage: "pause" + shape) }
        } else {
            Button(intent: PlayIntent()) { Label("Play", systemImage: "play" + shape) }
        }
    }

    /// Runs on by itself while playing, from the span the app wrote
    private func progress(_ timing: NowPlayingSnapshot.Timing) -> some View {
        Group {
            if let paused = timing.paused {
                ProgressView(value: paused.timeIntervalSince(timing.start), total: timing.end.timeIntervalSince(timing.start))
            } else {
                ProgressView(timerInterval: timing.start...timing.end, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
            }
        }
        .tint(.primary)
        .accessibilityLabel("Position")
    }

    @ViewBuilder private func bar(_ song: NowPlayingSnapshot) -> some View {
        if let timing = song.timing {
            let span = timing.start...timing.end
            VStack(spacing: 4) {
                progress(timing).progressViewStyle(.linear)
                if [.systemMedium, .systemLarge, .systemExtraLarge].contains(family), let total = timing.total {
                    HStack {
                        Text(timerInterval: span, pauseTime: timing.paused, countsDown: false)
                        Text(verbatim: total).layoutPriority(1)
                    }
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}
