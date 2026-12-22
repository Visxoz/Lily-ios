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
    @Environment(\.isBackgrounded) private var isBackgrounded
    /// Kept with the stream it was read for, so a skip never shows the last song's format
    @State private var read: (stream: ResolvedStream, format: PlayingFormat, source: AudioSource)?
    /// Kept with the song it was read for; Monochrome's answer can land after YouTube's stream plays
    /// With the minute, so the link's minutes stay fresh while a redraw comes only on a change
    @State private var lossless: (id: String, outcome: Monochrome.Outcome?, minute: Int)?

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
        let polled = app.settings.value.lossless && !isBackgrounded ? player.current?.id : nil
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
        .task(id: polled) {
            guard let id = polled else { return }
            // Polled while open, as a later lookup can change it
            while !Task.isCancelled {
                let next = (id: id, outcome: Monochrome.outcome(for: id), minute: Int(Date.now.timeIntervalSince1970 / 60))
                if lossless.map({ $0 != next }) ?? true { lossless = next }
                try? await Task.sleep(for: .seconds(1))
            }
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
            if stream.itag > 0, !stream.isLossless { rows.append(Row(name: "itag", value: "\(stream.itag)")) }
            add("File size", stream.contentLength > 0 ? stream.contentLength.formatted(.byteCount(style: .file)) : nil)
            add("Client", player.servingClient)
            add("Premium", stream.isPremium ? String(localized: "Yes") : String(localized: "No"))
        }
        if let read {
            add("Source", Self.name(of: read.source))
        }
        if settings.lossless, let current = player.current {
            let outcome = lossless.flatMap { $0.id == current.id ? $0.outcome : nil }
            // What's left of the signed link, which right after the song starts is how long Monochrome's links last
            let playing = stream?.losslessExpiry.map { String(localized: "Playing lossless · link \(max(0, Int($0.timeIntervalSinceNow / 60))) min") }
            add("Lossless", stream?.isLossless == true ? playing ?? String(localized: "Playing lossless") : Self.phrase(outcome))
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

    /// Why the song isn't lossless, never naming Monochrome's answer
    private static func phrase(_ outcome: Monochrome.Outcome?) -> String {
        switch outcome {
        case nil: String(localized: "Not asked yet")
        case .lossless: String(localized: "Found, but YouTube's playing")
        case .checking: String(localized: "Waiting for Cloudflare's check")
        case .checkFailed(.noBox): String(localized: "Cloudflare's check didn't pass: no box appeared")
        case .checkFailed(.oddBox): String(localized: "Cloudflare's check didn't pass: the box was an unexpected size")
        case .checkFailed(.refusedBox): String(localized: "Cloudflare's check didn't pass: the box failed Lily's checks")
        case .checkFailed(.pageFailed): String(localized: "Cloudflare's check didn't pass: the page failed to load")
        case .checkFailed(.timedOut): String(localized: "Cloudflare's check didn't pass: it timed out")
        case .needsTap: String(localized: "Cloudflare's check wants a tap; Lily asks again later, or turn Lossless off and on")
        case .declined: String(localized: "Cloudflare's check was put off; turn Lossless off and on to try again")
        case .refused: String(localized: "Monochrome refused the session; Lily tries again later, or turn Lossless off and on")
        case .rateLimited: String(localized: "Monochrome asked Lily to slow down")
        case .resting: String(localized: "Resting after a failure")
        case .restingLong: String(localized: "Resting after repeated failures; Lily tries again within two hours, or turn Lossless off and on")
        case .noMatch: String(localized: "No exact match on Monochrome")
        case .unavailable: String(localized: "Monochrome doesn't have it")
        case .notFLAC: String(localized: "The file isn't FLAC")
        case .unsupported: String(localized: "A FLAC Lily can't play")
        case .otherLength: String(localized: "The file's length doesn't match")
        case .wrongSize: String(localized: "The file's size doesn't fit its length")
        case .unreadable: String(localized: "Monochrome's answer couldn't be read")
        case .unreachable: String(localized: "Monochrome couldn't be reached")
        case .hostNotAllowed: String(localized: "Audio from an address Lily won't open")
        case .notPublic: String(localized: "The audio's address isn't public; a VPN or proxy can cause this")
        case .audioRefused: String(localized: "The audio's server refused it")
        case .audioUnreachable: String(localized: "The audio's server couldn't be reached")
        case .noRanges: String(localized: "The file can't be streamed in parts")
        case .timedOut, .late: String(localized: "Monochrome took too long")
        case .failedToPlay: String(localized: "The file failed to play")
        case .expired: String(localized: "The file's link ran out")
        case .stalled: String(localized: "The file's server stopped sending it")
        case .cutOff: String(localized: "The download broke off")
        case .video: String(localized: "Not asked for videos")
        case .upload: String(localized: "Not asked for uploads")
        case .noDetails: String(localized: "Not asked without a length and artist")
        case .guess: String(localized: "Not asked ahead of time")
        case .metered: String(localized: "Not on mobile data or Low Data Mode")
        case .offline: String(localized: "Not asked offline")
        }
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
