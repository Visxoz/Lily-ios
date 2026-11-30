import SwiftUI
import YTMCore

/// The player loads lyrics only while this shows, which Now Playing tells it.
struct LyricsPanel: View {
    /// The options row above loaded lyrics, toggled from the panel's header and always shown stood
    let showsOptions: Bool
    /// For a pull down past the top of the lines.
    let close: () -> Void

    @Environment(AppModel.self) private var app
    /// Here rather than in the options, which go while a pick reloads the lyrics
    @State private var sources: LyricsOptions.Sources?

    var body: some View {
        let player = app.player
        Group {
            switch player.lyrics {
            case .loading:
                // Lines of `LyricLine`'s height and spacing.
                VStack(alignment: .leading, spacing: 19) {
                    ForEach(0..<8, id: \.self) { Bone(width: Bone.length($0) * 1.5, height: 20) }
                }
                .padding(.horizontal, NowPlayingScreen.padding)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .skeleton()
            case .loaded(let lyrics):
                LyricsLines(lyrics: lyrics, showsOptions: showsOptions, sources: $sources, close: close)
            case .idle, .unavailable, .failed:
                // A source with none always shows the options, the only way to another or back to Automatic
                LyricsLines(
                    lyrics: Lyrics(lines: [player.lyrics.message ?? ""]), showsOptions: player.lyrics == .unavailable,
                    sources: $sources, close: close
                )
            }
        }
        // Each song starts afresh: at the top, following the singing.
        .id(player.current?.id)
    }
}

/// Scrolling by hand stops the following until a few seconds after the list comes to rest.
private struct LyricsLines: View {
    let lyrics: Lyrics
    let showsOptions: Bool
    @Binding var sources: LyricsOptions.Sources?
    let close: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @State private var current: Int?
    @State private var position = ScrollPosition(idType: Int.self)
    @State private var phase = ScrollPhase.idle
    /// Whether the list keeps the line being sung in the middle.
    @State private var following = true
    /// Bumped each time the user lets go of the list, restarting the wait to follow again.
    @State private var released = 0
    /// Flips only on crossing the top edge, so the mask redraws rarely
    @State private var underTop = false

    private static let resumeAfter = Duration.seconds(3)
    private static let margin: CGFloat = 16
    /// Taller than a line, so lines fade before the edge
    private static let topFadeHeight: CGFloat = 48
    private static let topFade = LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)

    var body: some View {
        let settings = app.settings.value
        let romanise = settings.lyricsRomanisation && lyrics.isRomanised
        let translate = settings.lyricsTranslation && lyrics.hasTranslations
        VStack(spacing: 0) {
            if showsOptions { LyricsOptions(lyrics: lyrics, sources: $sources, current: $current) }
            lines(romanise: romanise, translate: translate, offset: app.player.lyricsPick.seconds)
        }
        // Rows change height as extras show or hide.
        .onChange(of: romanise) { glide() }
        .onChange(of: translate) { glide() }
    }

    /// `offset` moves the lines later, earlier below zero
    private func lines(romanise: Bool, translate: Bool, offset: Double) -> some View {
        let synced = lyrics.isSynced
        let wordSynced = lyrics.isWordSynced
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(lyrics.lines.indices, id: \.self) { index in
                    LyricLine(
                        text: lyrics.lines[index],
                        words: wordSynced && index == current ? lyrics.words[index] : [],
                        romanised: romanise ? lyrics.romanised[index] : "",
                        translation: translate ? lyrics.translations[index] : "",
                        lit: !synced || index == current,
                        // Only the lit line fills by the clock, so a nudge redraws it alone
                        offset: index == current ? offset : 0
                    )
                        .onTapGesture { if synced { seek(to: index, offset: offset) } }
                        .accessibilityAddTraits(synced ? .isButton : [])
                }
                if !lyrics.source.isEmpty {
                    Text(lyrics.source)
                        .scaledFont(12)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, NowPlayingScreen.padding)
            .padding(.vertical, Self.margin)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($position, anchor: .center)
        .onScrollPhaseChange { old, new, context in
            scrolled(new)
            if pulledPastTop(old, new, context.geometry) { close() }
        }
        // Past the top padding, where the first line meets the edge
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > Self.margin } action: {
            underTop = $1
        }
        .task(id: released) {
            guard released > 0 else { return }
            try? await Task.sleep(for: Self.resumeAfter)
            guard !Task.isCancelled, phase == .idle else { return }
            following = true
            glide()
        }
        .background {
            if synced {
                LyricClock(lyrics: lyrics, offset: offset) { line in
                    current = line
                    glide()
                }
            }
        }
    }

    private func scrolled(_ new: ScrollPhase) {
        let byHand = phase == .interacting || phase == .decelerating
        phase = new
        switch new {
        case .interacting:
            following = false
        case .idle where byHand:
            released += 1
        default:
            break
        }
    }

    private func seek(to index: Int, offset: Double) {
        app.player.seek(to: max(0, lyrics.starts[index] + offset))
        current = index
        following = true
        glide()
    }

    /// Glides the lit line to the middle, unless the user has the list.
    private func glide() {
        guard following, let current else { return }
        withAnimation(.easeOut(duration: 0.5)) { position.scrollTo(id: current, anchor: .center) }
    }
}

/// The line being sung, polled while playing and on a seek, which may come while paused; reported
/// only when it changes, so the lines redraw once a line rather than every frame.
private struct LyricClock: View {
    let lyrics: Lyrics
    let offset: Double
    let changed: (Int?) -> Void

    @Environment(AppModel.self) private var app

    var body: some View {
        let player = app.player
        TimelineView(.animation(minimumInterval: 0.05, paused: !player.isPlaying)) { _ in
            Color.clear
                .onChange(of: line(at: player.currentTime), initial: true) { _, line in changed(line) }
        }
        // A seek lights its line whatever the pause.
        .onChange(of: player.lastSeek) { _, seek in changed(line(at: seek.to)) }
    }

    /// A millisecond over, as a tapped line's start moved by the offset and back can round to just before it
    private func line(at time: Double) -> Int? {
        lyrics.lineIndex(at: time - offset + 0.001)
    }
}

private struct LyricLine: View {
    let text: String
    /// Filled in as sung on the line being sung word by word; empty on the others.
    let words: [Lyrics.Word]
    /// Each shown beneath the line unless empty.
    let romanised: String, translation: String
    let lit: Bool
    /// Seconds the words fill later, earlier below zero
    let offset: Double

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if words.isEmpty {
                    Text(text)
                } else {
                    let sung = words.reduce(Text(verbatim: "")) { line, word in
                        let tagged = Text(verbatim: word.text).customAttribute(SungWord(start: word.start, end: word.end))
                        return Text("\(line)\(tagged)")
                    }
                    let end = words.reduce(0.0) { max($0, $1.start, $1.end) }
                    // 30 fps sweeps a word smoothly at half the redraws; capped at `end`, a sung line stops changing through a gap.
                    Playhead(interval: 1.0 / 30) { time in sung.textRenderer(SungFill(time: min(time - offset, end))) }
                        .accessibilityLabel(text)
                }
            }
            // Swapped at once as a line starts or ends, so its two forms never stand together mid-fade.
            .transition(.identity)
            .scaledFont(22, weight: .bold)
            .foregroundStyle(theme.text)
            if !romanised.isEmpty { extra(romanised) }
            if !translation.isEmpty { extra(translation) }
        }
        .opacity(lit ? 1 : SungFill.dim)
        // A line filling in word by word dims its own unsung words, so it lights at once.
        .animation(words.isEmpty ? Theme.normal : nil, value: lit)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func extra(_ text: String) -> some View {
        Text(verbatim: text)
            .scaledFont(16, weight: .semibold)
            .foregroundStyle(theme.textSecondary)
    }
}

private nonisolated struct SungWord: TextAttribute {
    let start: Double
    let end: Double

    /// How much of the word has been sung by `time`; one without length lights once it starts.
    func fraction(at time: Double) -> Double {
        end > start ? min(max((time - start) / (end - start), 0), 1) : time >= start ? 1 : 0
    }
}

/// Draws each word dim, then lit from its start as far as it has been sung.
private nonisolated struct SungFill: TextRenderer {
    static let dim = 0.5

    let time: Double

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                let fraction = run[SungWord.self]?.fraction(at: time) ?? 1
                guard fraction < 1 else {
                    context.draw(run)
                    continue
                }
                var unsung = context
                unsung.opacity = Self.dim
                unsung.draw(run)
                if fraction > 0 {
                    let bounds = run.typographicBounds.rect
                    let width = bounds.width * fraction
                    // From the right in right-to-left scripts; thrice the run's height, so accents are not cut.
                    let lit = CGRect(
                        x: run.layoutDirection == .rightToLeft ? bounds.maxX - width : bounds.minX, y: bounds.minY - bounds.height,
                        width: width, height: bounds.height * 3)
                    var sung = context
                    sung.clip(to: Path(lit))
                    sung.draw(run)
                }
            }
        }
    }
}
