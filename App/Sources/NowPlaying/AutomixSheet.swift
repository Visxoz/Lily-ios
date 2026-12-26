import SwiftUI
import YTMAudio
import YTMCore
import YTMPlayback

extension AppModel {
    /// Shared by the pill and the sheet it opens
    var offersAutomix: Bool { automix && player.canAutomix }
}

/// Automix at work, both songs' tempos with the countdown into their blend, then the blend
struct AutomixSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 24) {
            if let track = app.player.current { songs(track) }
        }
        // Text that grows a line must outgrow the sheet, or it's cut short and the sheet never grows to fit it
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 480)
        .padding([.horizontal, .bottom], Metrics.pagePadding)
        .frame(maxWidth: .infinity)
        .fittedSheet("Automix")
        .onChange(of: app.offersAutomix) { if !$1 { dismiss() } }
    }

    @ViewBuilder
    private func songs(_ track: Track) -> some View {
        let player = app.player
        let state = player.automixState
        if case .blending(let blend) = state?.stage {
            HStack(alignment: .top, spacing: 16) {
                if let outgoing = player.outgoing {
                    SongTempo(
                        caption: "Mixing out", track: outgoing, bpm: blend.outgoing?.bpm,
                        beat: { blend.phase(at: $0).outgoing }, played: { blend.bpm(at: blend.progress(at: $0)).outgoing }
                    )
                }
                SongTempo(
                    caption: "Mixing in", track: track, bpm: blend.incoming?.bpm,
                    beat: { blend.phase(at: $0).incoming }, played: { blend.bpm(at: blend.progress(at: $0)).incoming }
                )
            }
            Playhead(interval: 0.25) { time in
                ProgressView(value: blend.progress(at: time)) {
                    Text("Mixing").scaledFont(17, weight: .bold).foregroundStyle(theme.text)
                }
                .tint(theme.accent)
            }
        } else {
            let next = player.automixNext
            let mixes = next?.mixes == true && state?.stage != .unmixed
            let planned: AutomixState.Blend? = if case .planned(let blend) = state?.stage { blend } else { nil }
            HStack(alignment: .top, spacing: 16) {
                SongTempo(
                    caption: "Now Playing", track: track, bpm: state?.bpm, awaited: mixes,
                    beat: planned?.outgoing.map { beat in { beat.phase(at: $0) } }
                )
                if let next {
                    SongTempo(caption: "Up next", track: next.track, bpm: state?.nextBPM, awaited: mixes)
                }
            }
            if let planned {
                BlendCountdown(blend: planned)
            } else {
                Text(plain: outlook(queued: next != nil, mixes: mixes))
                    .scaledFont(15)
                    .foregroundStyle(theme.textSecondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func outlook(queued: Bool, mixes: Bool) -> LocalizedStringResource {
        guard queued else { return "Nothing is queued after this song." }
        return mixes ? "Automix reads the next song near the end of this one." : "The next song won't be mixed in."
    }
}

private struct SongTempo: View {
    let caption: LocalizedStringResource
    let track: Track
    let bpm: Double?
    /// Still to be read for a mix ahead, so a tempo missing may yet come
    var awaited = false
    /// How far past a beat the song is at a playhead, only while Automix has a grid for it
    var beat: ((Double) -> Double?)?
    /// The tempo a blend plays it at
    var played: ((Double) -> Double?)?

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            Text(plain: caption).headerLabel(theme.textSecondary)
            ArtworkView(url: track.thumbnail, size: Metrics.topResultEdge, radius: Metrics.cardArtRadius)
            VStack(spacing: 2) {
                Text(track.title).scaledFont(15, weight: .bold).foregroundStyle(theme.text)
                Text(track.artistNames).scaledFont(13).foregroundStyle(theme.textSecondary)
            }
            .minimumScaleFactor(1)
            if let bpm {
                let whole = Int(bpm.rounded())
                VStack(spacing: 0) {
                    Text(whole, format: .number).scaledFont(44, weight: .heavy).foregroundStyle(theme.text)
                    Text("BPM").scaledFont(12, weight: .bold).foregroundStyle(theme.textSecondary)
                }
                .accessibilityElement()
                .accessibilityLabel("\(whole) BPM")
                if let beat, !reduceMotion { BeatPulse(beat: beat) }
                if let played { PlayedTempo(own: whole, played: played) }
            } else if awaited {
                Text("BPM not known yet").scaledFont(13).foregroundStyle(theme.textSecondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// Looked at twice a second until the song reaches the part with a grid, and only then drawn on each beat
private struct BeatPulse: View {
    let beat: (Double) -> Double?

    @Environment(\.theme) private var theme

    var body: some View {
        Playhead(interval: 0.5) { time in
            if beat(time) != nil {
                Playhead(interval: 1.0 / 30) { time in
                    let glow = 1 - (beat(time) ?? 1)
                    Circle()
                        .fill(theme.accent)
                        .opacity(0.2 + 0.8 * glow)
                        .scaleEffect(0.6 + 0.4 * glow)
                }
            }
        }
        .frame(width: 10, height: 10)
        .accessibilityHidden(true)
    }
}

private struct PlayedTempo: View {
    let own: Int
    let played: (Double) -> Double?

    @Environment(\.theme) private var theme

    var body: some View {
        Playhead(interval: 0.25) { time in
            let now = played(time).map { Int($0.rounded()) }.flatMap { $0 == own ? nil : $0 }
            // Always laid out, so the bar below stays put as the tempo meets the song's own
            (now.map { Text("Playing at \($0) BPM") } ?? Text(verbatim: " "))
                .scaledFont(13)
                .foregroundStyle(theme.textSecondary)
                .accessibilityHidden(now == nil)
        }
    }
}

private struct BlendCountdown: View {
    let blend: AutomixState.Blend

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        let speed = app.player.playbackSpeed
        VStack(spacing: 4) {
            Playhead(interval: 0.25) { time in
                Text("Mixes in \(Formatting.duration(Int((max(blend.start - time, 0) / speed).rounded(.up))))")
                    .scaledFont(17, weight: .bold)
                    .monospacedDigit()
                    .foregroundStyle(theme.text)
            }
            Text(blend.synced ? "The beats will be matched." : "The beats won't be matched.")
                .scaledFont(13)
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}
