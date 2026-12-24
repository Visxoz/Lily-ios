import SwiftUI
import YTMCore
import YTMPlayback

/// The lines and chapters light at their own timestamps, even when the song changes speed
nonisolated enum TimedRows: Equatable {
    case lyrics(Lyrics, offset: Double)
    case chapters([Chapter])

    func index(at time: Double) -> Int? {
        switch self {
        case .lyrics(let lyrics, let offset): lyrics.lineIndex(at: time, offset: offset)
        case .chapters(let chapters): chapters.index(at: time)
        }
    }

    /// A receiver can jump back without a seek, as can a loop that reaches the words
    static func canHoldFill(until cutoff: Double, loop: ClosedRange<Double>?, remote: Bool) -> Bool {
        !remote && (loop?.lowerBound ?? .infinity) >= cutoff
    }

    func wait(after index: Int?, at time: Double, speed: Double, checking: Bool, automix: Bool = false, duration: TimeInterval = 0) -> Double? {
        let next = (index ?? -1) + 1
        let start: Double?
        let recheck: Double
        switch self {
        case .lyrics(let lyrics, let offset):
            start = next < lyrics.starts.count ? lyrics.starts[next] + offset : nil
            recheck = 0.25
        case .chapters(let chapters):
            start = next < chapters.count ? chapters[next].start : nil
            recheck = 0.5
        }
        // Once the last row lights only a seek, a loop or a new play can change it
        guard let start, start.isFinite else { return checking ? 0.5 : nil }
        let rate = max(speed, 0.25)
        let remaining = max((start - time) / rate, 0.008)
        // Automix only shifts playback rate inside intro (up to 30 s) and outro (last 35 s) blend windows, so the middle sleeps event-driven
        let inBlend = automix && (time < 32 || (duration > 0 && duration - time < 35))
        if checking || inBlend { return min(remaining, recheck) }
        // Check the audio clock again just before the change to catch any drift over a long chapter
        var delay = remaining > 0.5 ? min(remaining - 0.125, 60) : remaining
        if automix, duration > 0 {
            let untilOutro = (duration - 35 - time) / rate
            delay = min(delay, max(untilOutro, 0.008))
        }
        return delay
    }
}

/// Position stays out of SwiftUI, only crossing a row changes the list
struct MarkerClock: View {
    private nonisolated struct Key: Equatable {
        let rows: TimedRows
        let running: Bool
        let speed: Double
        let seek: Seek
        let presentations: Int
        let checking: Bool
        let automix: Bool
    }

    let rows: TimedRows
    let seekHold: SeekHold
    let changed: (Int?) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.offPage) private var offPage
    @Environment(\.isBackgrounded) private var isBackgrounded

    var body: some View {
        let player = app.player
        let hidden = offPage || isBackgrounded
        let key: Key? = if hidden {
            nil
        } else {
            Key(
                rows: rows,
                running: player.isPlaying && (player.casting != nil || !player.isBuffering),
                speed: player.playbackSpeed, seek: player.lastSeek, presentations: player.presentations,
                // These can move the clock without a seek, episodes never blend
                checking: player.casting != nil || player.loop != nil,
                automix: app.automix && player.current?.isEpisode != true
            )
        }
        Color.clear
            .onChange(of: player.lastSeek) { _, seek in
                seekHold.record(seek: seek, presentation: player.presentations)
                if !hidden { changed(rows.index(at: seek.to)) }
            }
            .onChange(of: player.presentations) { seekHold.reset(for: player) }
            .task(id: key) {
                // Coming back after a pause on the Lock Screen needs one fresh position.
                guard let key else { return }
                // Give a seek or a fresh start time to reach the speakers
                let settled = ContinuousClock.now + .seconds(1)
                while !Task.isCancelled {
                    let time = seekHold.time(for: player)
                    let index = rows.index(at: time)
                    changed(index)
                    guard key.running, let delay = rows.wait(
                        after: index, at: time, speed: key.speed,
                        checking: key.checking || ContinuousClock.now < settled,
                        automix: key.automix, duration: player.duration
                    ) else { return }
                    do {
                        // Even a minute-long sleep must leave time for the check just before the next line
                        let slack = Duration.milliseconds(delay > 0.5 ? 30 : 2)
                        try await Task.sleep(for: .seconds(delay), tolerance: slack)
                    } catch {
                        return
                    }
                }
            }
    }
}

/// The dots and words share the same 30 fps fill, a stalled local clock has nothing to animate
struct LyricFillClock<Content: View>: View {
    let end: Double
    let offset: Double
    let seekHold: SeekHold
    @ViewBuilder let content: (Double) -> Content

    @Environment(AppModel.self) private var app
    @State private var finished = false

    var body: some View {
        let player = app.player
        let cutoff = end + 0.25
        let held = finished && TimedRows.canHoldFill(until: cutoff + offset, loop: player.loop, remote: player.casting != nil)
        Playhead(interval: 1.0 / 30, held: held, seekHold: seekHold) { time in
            let at = time - offset
            content(at)
                .onChange(of: at >= cutoff, initial: true) { _, done in finished = done }
        }
        .onChange(of: player.lastSeek) { _, seek in finished = seek.to - offset >= cutoff }
        .onChange(of: player.presentations) { finished = false }
        .onChange(of: offset) { finished = seekHold.time(for: player) - offset >= cutoff }
        .onChange(of: end) { finished = seekHold.time(for: player) - offset >= cutoff }
    }
}

/// Updates apart from the views around it, in a hosting view that keeps their environment
struct OwnTree<Content: View>: UIViewRepresentable {
    @ViewBuilder let content: Content

    func makeUIView(context: Context) -> UIView {
        configuration(context).makeContentView()
    }

    func updateUIView(_ view: UIView, context: Context) {
        (view as? any UIContentView)?.configuration = configuration(context)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    private func configuration(_ context: Context) -> some UIContentConfiguration {
        UIHostingConfiguration { content.environment(\.self, context.environment) }.margins(.all, 0)
    }
}
