import SwiftUI
import UIKit
import YTMAudio
import YTMCore
import YTMPlayback

/// What's really playing, from the quality badge, never the stream's URL or headers
struct StatsForNerdsSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    /// Kept with the stream it was read for, so a skip never shows the last song's format
    @State private var read: (stream: ResolvedStream, format: PlayingFormat, source: AudioSource)?

    private struct Row {
        let name: String
        let value: String
    }

    /// Read again only when these change, as the format's known once the song sounds. Presentations
    /// catches a replay of the same stream, which may now come from the cached copy
    private struct Moment: Equatable {
        let presentations: Int
        let stream: ResolvedStream?
        let output: OutputDevice?
        let buffering: Bool
    }

    var body: some View {
        let player = app.player
        let rows = statRows()
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(rows, id: \.name) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 16) {
                            Text(verbatim: row.name)
                                .foregroundStyle(theme.textSecondary)
                            Spacer(minLength: 0)
                            Text(verbatim: row.value)
                                .foregroundStyle(theme.text)
                                .multilineTextAlignment(.trailing)
                        }
                        .scaledFont(15)
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(Metrics.pagePadding)
            }
            .overlay(alignment: .bottom) { ToastView() }
            .sheetChrome("Stats for nerds", dismiss: dismiss, theme: theme)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Copy") {
                        UIPasteboard.general.string = rows.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
                        app.showToast("Stats copied")
                    }
                    .tint(theme.text)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task(id: Moment(presentations: player.presentations, stream: player.stream, output: player.output, buffering: player.isBuffering)) {
            let stream = player.stream
            let details = await player.playingDetails()
            // A newer read may have landed while this one hopped
            guard !Task.isCancelled else { return }
            guard let stream, let details else {
                read = nil
                return
            }
            read = (stream, details.format, details.source)
        }
    }

    /// Rows nothing knows yet are left out, never guessed
    private func statRows() -> [Row] {
        let player = app.player
        let settings = app.settings.value
        var rows: [Row] = []
        func add(_ name: LocalizedStringResource, _ value: String?) {
            if let value { rows.append(Row(name: String(localized: name), value: value)) }
        }
        let stream = player.stream
        let read = self.read.flatMap { $0.stream == stream ? $0 : nil }
        if let stream {
            add("Codec", stream.codec.rawValue.uppercased())
            add("Bitrate", stream.bitrate > 0 ? String(localized: "\((stream.bitrate + 500) / 1000) kbps") : nil)
        }
        if let read {
            add("Sample rate", Self.kilohertz(read.format.sampleRate))
            add("Bit depth", read.format.bitDepth.map { String(localized: "\($0)-bit") })
            add("Channels", read.format.channels == 1 ? String(localized: "Mono") : String(localized: "Stereo"))
        }
        if let stream {
            // YouTube's own term, left untranslated
            if stream.itag > 0 { rows.append(Row(name: "itag", value: "\(stream.itag)")) }
            add("File size", stream.contentLength > 0 ? stream.contentLength.formatted(.byteCount(style: .file)) : nil)
            add("Client", player.servingClient)
            add("Premium", stream.isPremium ? String(localized: "Yes") : String(localized: "No"))
        }
        if let read {
            add("Source", Self.name(of: read.source))
        }
        add("Loudness", stream?.levelledLoudnessDb.map(Self.decibels))
        if let read {
            add("Normalisation", read.format.gain.map { Self.decibels(20 * log10(Double($0))) } ?? String(localized: "Off"))
        }
        add("Speed", player.playbackSpeed.formatted() + "×")
        add("Equaliser", String(localized: EqualiserScreen.summary(settings)))
        add("Headphone correction", String(localized: HeadphoneScreen.summary(settings, on: player.output)))
        add("Stereo", Self.stereo(settings))
        add("Reverb", settings.reverb.name)
        add("Output", player.output?.name)
        add("Output sample rate", read?.format.outputRate.map(Self.kilohertz))
        return rows
    }

    private static func kilohertz(_ rate: Double) -> String {
        String(localized: "\((rate / 1000).formatted(.number.precision(.fractionLength(0...1)))) kHz")
    }

    private static func decibels(_ value: Double) -> String {
        String(localized: "\(value.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false)))) dB")
    }

    private static func name(of source: AudioSource) -> String {
        switch source {
        case .streaming: String(localized: "Streaming")
        case .cachedCopy: String(localized: "Cached copy")
        case .download: String(localized: "Download")
        case .yourFile: String(localized: "Your file")
        }
    }

    private static func stereo(_ settings: Settings) -> String {
        var effects: [String] = []
        if settings.widen { effects.append(String(localized: "Wide stereo")) }
        if settings.crossfeed != .off { effects.append(String(localized: "Crossfeed")) }
        if settings.mono { effects.append(String(localized: "Mono")) }
        if settings.balance != 0 { effects.append(SoundSettings.balanceDetail(settings.balance)) }
        return effects.isEmpty ? String(localized: "Off") : effects.formatted(.list(type: .and))
    }
}
