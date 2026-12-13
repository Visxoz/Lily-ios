import SwiftUI
import YTMCore

/// Polled four times a second, a drag seeks only once let go
struct Scrubber: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    /// Where the bar is being dragged to, as a fraction of the song.
    @State private var scrubbing: Double?

    var body: some View {
        let player = app.player
        let length = player.duration
        let total = Formatting.duration(Int(length))
        let showsRemaining = app.settings.value.showsTimeRemaining
        let chapters = player.current?.isEpisode == true ? player.markers?.chapters ?? [] : []
        let segments = player.segments
        // Inside the bar only, none while the length is 0 as nan and infinity fail both
        // Sorted, as the gaps are cut in order
        let edges: [Double] = chapters.map(\.start) + segments.flatMap { [$0.start, $0.end] }
        let marks: [Double] = edges.map { $0 / length }.filter { $0 > 0 && $0 < 1 }.sorted()
        // A start alone shows as one tick
        let span = player.loop ?? player.loopStart.map { $0...$0 }
        let loop = length > 0 ? span.map { min($0.lowerBound / length, 1)...min($0.upperBound / length, 1) } : nil
        Playhead(interval: 0.25, held: scrubbing != nil) { time in
            let position = scrubbing.map { $0 * length } ?? time
            let played = Formatting.duration(Int(position))
            let skipped = segments.first { $0.start <= position && position < $0.end }.map { String(localized: $0.category.name) }
            let chapter = skipped ?? chapters.index(at: position).map { chapters[$0].title }
            VStack(spacing: 0) {
                BarSlider(
                    value: length > 0 ? position / length : 0,
                    buffered: player.bufferedFraction,
                    marks: marks,
                    valueText: chapter.map { String(localized: "\(played) of \(total), \($0)") } ?? String(localized: "\(played) of \(total)"),
                    loop: loop,
                    // 5 s a swipe whatever the length, the bar's off at 0
                    step: length > 0 ? 5 / length : 0.05,
                    changed: { scrubbing = $0 }
                ) { fraction in
                    player.seek(to: fraction * length)
                    scrubbing = nil
                }
                .disabled(length <= 0)
                .accessibilityLabel("Position")
                HStack {
                    Text(played).monospacedDigit()
                    Text(chapter ?? "")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                    // Whole seconds of each, so played and left add up to the length
                    Text(showsRemaining ? "-" + Formatting.duration(Int(length) - Int(position)) : total)
                        .monospacedDigit()
                        // A bigger target out to the left and below only, as above is the slider's, the layout kept
                        .padding(.leading, 24).padding(.bottom, 12)
                        .contentShape(Rectangle())
                        .onTapGesture { app.settings.value.showsTimeRemaining.toggle() }
                        .padding(.leading, -24).padding(.bottom, -12)
                }
                .scaledFont(12)
                .foregroundStyle(theme.textSecondary)
                .accessibilityHidden(true)
            }
        }
        // Down to the top of the track, as its translucency would show an overlap
        .background(alignment: .top) {
            ReplayCurveView().frame(height: (BarSlider.touchHeight - BarSlider.barHeight) / 2)
        }
    }
}
