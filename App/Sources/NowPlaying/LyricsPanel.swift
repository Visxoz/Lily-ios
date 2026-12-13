import SwiftUI
import YTMCore
import YTMPlayback

/// The player loads lyrics only while this shows, which Now Playing tells it.
struct LyricsPanel: View {
    /// Toggled from the panel's header, always shown when stood
    let showsOptions: Bool
    /// For a pull down past the top of the lines.
    let close: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.offPage) private var offPage
    /// Here rather than in the options, which go while a pick reloads the lyrics
    @State private var sources: LyricsOptions.Sources?
    @State private var phone = PhoneLyrics()

    var body: some View {
        let player = app.player
        Group {
            switch player.lyrics {
            // An episode never has lyrics
            case _ where player.current?.isEpisode == true:
                ChaptersPanel(close: close)
            case .loading:
                if offPage {
                    Color.clear
                } else {
                    // Lines of `LyricLine`'s height and spacing
                    VStack(alignment: .leading, spacing: 19) {
                        ForEach(0..<8, id: \.self) { Bone(width: Bone.length($0) * 1.5, height: 20) }
                    }
                    .padding(.horizontal, NowPlayingScreen.padding)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .skeleton()
                }
            case .loaded(let lyrics):
                let made = phone.made(for: lyrics.lines)
                LyricsLines(lyrics: lyrics, phone: made, showsOptions: showsOptions, sources: $sources, close: close)
                    .phoneLyrics(
                        phone, made: made, for: lyrics, id: player.current?.id, showsOptions: showsOptions,
                        translating: app.lyricsTranslation != .off, romanising: app.lyricsRomanisation
                    )
            case .idle, .unavailable, .failed:
                // Options always show here, the only way to another source or Automatic
                LyricsLines(
                    lyrics: Lyrics(lines: [player.lyrics.message ?? ""]), phone: nil,
                    showsOptions: player.lyrics == .unavailable, sources: $sources, close: close
                )
            }
        }
        // Each song starts afresh, at the top and following the singing
        .id(player.current?.id)
    }
}

/// Non-observable scroll tracker so touching, scrolling and releasing never redraw the lyrics list
private final class ScrollFollow {
    var phase = ScrollPhase.idle
    var following = true
    var resume: Task<Void, Never>?

    func scrolled(_ new: ScrollPhase, after delay: Duration, onResume: @escaping @MainActor () -> Void) {
        let byHand = phase == .interacting || phase == .decelerating
        phase = new
        switch new {
        case .interacting:
            following = false
            resume?.cancel()
            resume = nil
        case .idle where byHand:
            resume?.cancel()
            resume = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, phase == .idle else { return }
                following = true
                onResume()
            }
        default:
            break
        }
    }

    func cancel() {
        resume?.cancel()
        resume = nil
    }
}

/// Cached per-song layout details so line advances never rescan Unicode scalars
private final class LyricsMetaCache {
    struct Meta {
        let rightToLeft: Bool
        let breaks: [Bool]
        let interludes: [Range<Double>?]
        let translatedHere: Bool
    }

    /// Hebrew, Arabic, Syriac, Thaana, N'Ko and their presentation forms
    private static let rightToLeftScripts: [ClosedRange<UInt32>] = [0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFC]
    /// Seconds a break must last for dots, as many files put a brief blank line between stanzas
    private static let minimumInterlude = 4.0

    private var cached: (lyrics: Lyrics, translatedOnly: Bool, translations: [String], meta: Meta)?

    func meta(for lyrics: Lyrics, translations: [String], translatedOnly: Bool) -> Meta {
        if let cached, cached.lyrics == lyrics, cached.translatedOnly == translatedOnly, cached.translations == translations {
            return cached.meta
        }
        let shown = translatedOnly && !translations.isEmpty ? translations : lyrics.lines
        let breaks = lyrics.lines.map(Lyrics.isBreak)
        let interludes: [Range<Double>?] = lyrics.lines.indices.map { index in
            guard lyrics.isSynced, breaks[index],
                  !lyrics.hasBackground || Lyrics.isBreak(lyrics.background[index])
            else { return nil }
            let start = lyrics.starts[index]
            let end = index + 1 < lyrics.starts.count ? lyrics.starts[index + 1] : lyrics.lineEnd(index)
            return end - start >= Self.minimumInterlude ? start..<end : nil
        }
        let built = Meta(
            rightToLeft: Self.readsRightToLeft(shown),
            breaks: breaks,
            interludes: interludes,
            translatedHere: !lyrics.hasTranslations && translations.contains { !$0.isEmpty }
        )
        cached = (lyrics, translatedOnly, translations, built)
        return built
    }

    /// Whether most lines' first letter is in a right-to-left script
    private static func readsRightToLeft(_ lines: [String]) -> Bool {
        var lettered = 0, rightToLeft = 0
        for line in lines {
            guard let letter = line.unicodeScalars.first(where: { $0.properties.isAlphabetic }) else { continue }
            lettered += 1
            if rightToLeftScripts.contains(where: { $0.contains(letter.value) }) { rightToLeft += 1 }
        }
        return rightToLeft * 2 > lettered
    }
}

/// Isolated so crossing the top edge during a 120 Hz scroll redraws only the top fade
private struct LyricsFadeMask: ViewModifier {
    let margin: CGFloat

    @State private var underTop = false

    /// Taller than a line, so lines fade before the edge
    private static let topFadeHeight: CGFloat = 48
    private static let topFade = LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)

    func body(content: Content) -> some View {
        content
            // Past the top padding, where the first line meets the edge
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > margin } action: {
                underTop = $1
            }
            // Only the lines fade, not the options or header
            .mask {
                VStack(spacing: 0) {
                    // Solid at rest, so the first line is clear
                    Self.topFade
                        .overlay { Color.black.opacity(underTop ? 0 : 1) }
                        .animation(Theme.normal, value: underTop)
                        .frame(height: Self.topFadeHeight)
                    SidePanel.fade
                }
            }
    }
}

/// Scrolling by hand stops the following until a few seconds after the list comes to rest.
private struct LyricsLines: View {
    let lyrics: Lyrics
    /// The phone's translation and romanisation, for lyrics lacking their own
    let phone: PhoneLyrics.Made?
    let showsOptions: Bool
    @Binding var sources: LyricsOptions.Sources?
    let close: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @State private var current: Int?
    @State private var position = ScrollPosition(idType: Int.self)
    @State private var follow = ScrollFollow()
    @State private var metaCache = LyricsMetaCache()
    /// Shared with the clock and sung lines so backward seeks never flash the old engine time
    @State private var seekHold = SeekHold()
    /// The run picked to share in original indices, nil when not picking
    @State private var picked: ClosedRange<Int>?
    /// The share sheet is on its way, its artwork maybe still loading
    @State private var opening = false
    @Environment(\.layoutDirection) private var layoutDirection

    private static let resumeAfter = Duration.seconds(3)
    private static let margin: CGFloat = 16
    /// Room under the last line for the share bar
    private static let barRoom: CGFloat = 64

    var body: some View {
        let romanised = app.lyricsRomanisation ? lyrics.romanised(or: phone) : []
        let translation = app.lyricsTranslation
        let translations = translation != .off ? lyrics.translations(or: phone) : []
        let translatedOnly = translation == .only
        let meta = metaCache.meta(for: lyrics, translations: translations, translatedOnly: translatedOnly)
        VStack(spacing: 0) {
            if showsOptions {
                LyricsOptions(
                    lyrics: lyrics, romanises: lyrics.isRomanised || phone?.romaniser != nil,
                    translates: lyrics.hasTranslations || phone?.pair != nil, sources: $sources, sharing: picked != nil || opening,
                    share: togglePicking
                )
            }
            lines(
                romanised: romanised, translations: translations, translatedOnly: translatedOnly,
                meta: meta, offset: app.player.lyricsOffset
            )
            .modifier(LyricsFadeMask(margin: Self.margin))
            // After the mask, so the bar never fades
            .overlay(alignment: .bottom) {
                if let picked {
                    HStack(spacing: 8) {
                        PillButton(title: "Cancel", action: endPicking)
                        // Not by index, as other lyrics can arrive a frame before the pick clears
                        Text("\(lyrics.pickable.count(where: picked.contains)) of \(Lyrics.maxShared)")
                            .scaledFont(14, weight: .bold)
                            .monospacedDigit()
                            .foregroundStyle(theme.textSecondary)
                        PillButton(title: "Share", primary: true) { share(picked) }
                    }
                    .padding(6)
                    .glassEffect(.regular, in: Capsule())
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    // Read before the lines, not after the whole song
                    .accessibilitySortPriority(1)
                }
            }
            .accessibilityElement(children: .contain)
        }
        // Rows change height as extras show or hide.
        .onChange(of: romanised.isEmpty) { glide() }
        .onChange(of: translations.isEmpty ? .off : translation) { glide() }
        // Another source's lyrics under the same song, so the run no longer fits
        .onChange(of: lyrics) { picked = nil }
        .onDisappear { follow.cancel() }
    }

    /// `offset` moves the lines later, earlier below zero
    private func lines(
        romanised: [String], translations: [String], translatedOnly: Bool,
        meta: LyricsMetaCache.Meta, offset: Double
    ) -> some View {
        let synced = lyrics.isSynced
        let wordSynced = lyrics.isWordSynced
        let background = lyrics.hasBackground
        let backgroundWordSynced = lyrics.isBackgroundWordSynced
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(lyrics.lines.indices, id: \.self) { index in
                    let translation = translations.isEmpty ? "" : translations[index]
                    // A line without one keeps the original, a swapped one lights whole as the timed words are the original
                    let swapped = translatedOnly && !translation.isEmpty
                    // Picking stills the clock's fill and lights the picked lines alone
                    let sung = picked == nil && index == current
                    let isPicked = picked?.contains(index) == true && !meta.breaks[index]
                    LyricLine(
                        text: swapped ? translation : lyrics.lines[index],
                        words: !swapped && wordSynced && sung ? lyrics.words[index] : [],
                        romanised: swapped || romanised.isEmpty ? "" : romanised[index],
                        translation: swapped ? "" : translation,
                        background: background ? lyrics.background[index] : "",
                        backgroundWords: backgroundWordSynced && sung ? lyrics.backgroundWords[index] : [],
                        trailing: lyrics.trailing.contains(index),
                        interlude: meta.interludes[index],
                        lit: picked == nil ? !synced || index == current : isPicked,
                        // Only the lit line fills by the clock, so a nudge redraws it alone
                        offset: sung ? offset : 0,
                        seekHold: seekHold
                    )
                    .equatable()
                    // Outset, so rows keep their height and boxes keep a gap
                    .background {
                        if isPicked {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(theme.ink.opacity(0.12))
                                .padding(.horizontal, -12)
                                .padding(.vertical, -4)
                        }
                    }
                    .onTapGesture {
                        if let run = picked {
                            withAnimation(Theme.fast) { picked = lyrics.picking(index, in: run) }
                        } else if synced {
                            seek(to: index, offset: offset)
                        }
                    }
                    .accessibilityAddTraits(synced || picked != nil ? .isButton : [])
                    .accessibilityAddTraits(isPicked ? .isSelected : [])
                }
                if !lyrics.source.isEmpty || meta.translatedHere {
                    VStack(alignment: .leading, spacing: 0) {
                        // Stored in English, compared and saved
                        if lyrics.source == Lyrics.fromFile {
                            Text("From your file")
                        } else if lyrics.source.hasPrefix("Source: ") {
                            Text("Source: \(String(lyrics.source.dropFirst("Source: ".count)))")
                        } else if !lyrics.source.isEmpty {
                            Text(lyrics.source)
                        }
                        if meta.translatedHere { Text("Translated on this phone") }
                    }
                    .scaledFont(12)
                    .foregroundStyle(theme.textSecondary)
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, NowPlayingScreen.padding)
            .padding(.vertical, Self.margin)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Lines only, so leading and duet sides mirror but the controls stay put
            .environment(\.layoutDirection, meta.rightToLeft ? .rightToLeft : layoutDirection)
        }
        .contentMargins(.bottom, picked == nil ? 0 : Self.barRoom, for: .scrollContent)
        .scrollPosition($position, anchor: .center)
        .onScrollPhaseChange { old, new, context in
            follow.scrolled(new, after: Self.resumeAfter) { glide() }
            if pulledPastTop(old, new, context.geometry) { close() }
        }
        .background {
            if synced {
                LyricClock(lyrics: lyrics, offset: offset, seekHold: seekHold) { line in
                    // checked here since @State reads live, the clock's task only sees a stale copy
                    guard line != current else { return }
                    current = line
                    glide()
                }
            }
        }
    }

    private func seek(to index: Int, offset: Double) {
        let player = app.player
        player.seek(to: max(0, lyrics.starts[index] + offset))
        seekHold.record(seek: player.lastSeek, presentation: player.presentations)
        current = index
        follow.cancel()
        follow.following = true
        glide()
    }

    /// From the line sung, or the middle one once scrolled away, a second tap ends it
    private func togglePicking() {
        guard !opening else { return }
        guard picked == nil else { return endPicking() }
        let start = lyrics.pickStart(at: (follow.following ? current : nil) ?? position.viewID(type: Int.self) ?? current)
        withAnimation(Theme.fast) { picked = start.map { $0...$0 } }
        if picked != nil { AccessibilityNotification.Announcement(String(localized: "Pick up to five lines")).post() }
    }

    private func endPicking() {
        withAnimation(Theme.fast) { picked = nil }
        follow.cancel()
        follow.following = true
        glide()
    }

    /// Share stays lit and shut until the sheet opens, so it can't open twice
    private func share(_ run: ClosedRange<Int>) {
        endPicking()
        opening = true
        Task {
            await app.shareLyrics(lyrics, run: run)
            opening = false
        }
    }

    /// Glides the lit line to the middle, unless the user has the list or is picking
    private func glide() {
        guard follow.following, picked == nil, let current else { return }
        withAnimation(.easeOut(duration: 0.5)) { position.scrollTo(id: current, anchor: .center) }
    }
}

/// Sleeps to the next line's timestamp instead of polling SwiftUI at 20 Hz, resting while paused or unseen
private struct LyricClock: View {
    private nonisolated struct Key: Equatable {
        let lyrics: Lyrics
        let offset: Double
        let playing: Bool
        let speed: Double
        let seek: Seek
        let presentations: Int
        let paused: Bool
    }

    let lyrics: Lyrics
    let offset: Double
    let seekHold: SeekHold
    let changed: (Int?) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.offPage) private var offPage
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let player = app.player
        let key = Key(
            lyrics: lyrics, offset: offset, playing: player.isPlaying, speed: player.playbackSpeed,
            seek: player.lastSeek, presentations: player.presentations, paused: offPage || scenePhase == .background
        )
        Color.clear
            .onChange(of: player.lastSeek) { _, seek in
                seekHold.record(seek: seek, presentation: player.presentations)
                changed(lyrics.lineIndex(at: seek.to, offset: offset))
            }
            .onChange(of: player.isPlaying) { _, playing in
                if playing { seekHold.resumed() }
            }
            .onChange(of: player.presentations) { seekHold.reset(for: player) }
            .task(id: key) {
                if !key.playing || key.paused {
                    changed(lyrics.lineIndex(at: seekHold.time(for: player), offset: offset))
                    return
                }
                while !Task.isCancelled {
                    let now = seekHold.time(for: player)
                    let line = lyrics.lineIndex(at: now, offset: offset)
                    changed(line)
                    let next = (line ?? -1) + 1
                    let wait: Double = if next < lyrics.starts.count {
                        // Capped at 0.25 s so silence skips, stalls or Cast drift stay tight without polling views
                        min(max((lyrics.starts[next] + offset - now) / max(key.speed, 0.25), 0.008), 0.25)
                    } else {
                        0.5
                    }
                    do {
                        try await Task.sleep(for: .seconds(wait))
                    } catch {
                        return
                    }
                }
            }
    }
}

private struct LyricLine: View, Equatable {
    let text: String
    /// Filled in as sung on the line being sung word by word, empty on the others
    let words: [Lyrics.Word]
    /// Each shown beneath the line unless empty.
    let romanised: String, translation: String
    /// Background vocals beneath the line, filled as it is
    let background: String, backgroundWords: [Lyrics.Word]
    /// A duet's second singer, on the trailing edge
    let trailing: Bool
    /// A synced break's span, drawn as dots that fill across it
    let interlude: Range<Double>?
    let lit: Bool
    /// Seconds the words fill later, earlier below zero
    let offset: Double
    let seekHold: SeekHold

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.words == rhs.words && lhs.romanised == rhs.romanised
            && lhs.translation == rhs.translation && lhs.background == rhs.background
            && lhs.backgroundWords == rhs.backgroundWords && lhs.trailing == rhs.trailing
            && lhs.interlude == rhs.interlude && lhs.lit == rhs.lit && lhs.offset == rhs.offset
            && lhs.seekHold === rhs.seekHold
    }

    var body: some View {
        let edge: Alignment = trailing ? .trailing : .leading
        VStack(alignment: edge.horizontal, spacing: 4) {
            Group {
                if let interlude {
                    // Only the lit break fills, and without motion it simply lights
                    Group {
                        if lit, !reduceMotion {
                            InterludeDotsView(interlude: interlude, offset: offset, seekHold: seekHold)
                        } else {
                            InterludeDots(filled: 3)
                        }
                    }
                    // One element for the dots outside the clock so VoiceOver can still reach the break to seek
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Instrumental")
                } else if words.isEmpty, backgroundWords.isEmpty {
                    Text(text)
                        .scaledFont(22, weight: .bold)
                        .foregroundStyle(theme.text)
                    if !background.isEmpty {
                        Text(background)
                            .scaledFont(18, weight: .bold)
                            .foregroundStyle(theme.textSecondary)
                    }
                } else {
                    SungLineView(
                        text: text, words: words, background: background, backgroundWords: backgroundWords,
                        alignment: edge.horizontal, offset: offset, seekHold: seekHold
                    )
                }
            }
            // Swapped at once as a line starts or ends, so its two forms never stand together mid-fade.
            .transition(.identity)
            if !romanised.isEmpty { extra(romanised) }
            if !translation.isEmpty { extra(translation) }
        }
        .multilineTextAlignment(trailing ? .trailing : .leading)
        .opacity(lit ? 1 : SungFill.dim)
        // A line filling in word by word dims its own unsung words, so it lights at once.
        .animation(words.isEmpty ? Theme.normal : nil, value: lit)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: edge)
        .contentShape(Rectangle())
    }

    private func extra(_ text: String) -> some View {
        Text(verbatim: text)
            .scaledFont(16, weight: .semibold)
            .foregroundStyle(theme.textSecondary)
    }
}

/// Drives word-by-word fill at 30 fps, smooth at half the redraws, and rests once the line's last word finishes
private struct SungLineView: View {
    private static let finishGrace = 0.25

    let line: SungText
    let behind: SungText
    let hasBackground: Bool
    let alignment: HorizontalAlignment
    let offset: Double
    let end: Double
    let seekHold: SeekHold

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @State private var finished = false

    init(
        text: String, words: [Lyrics.Word], background: String, backgroundWords: [Lyrics.Word],
        alignment: HorizontalAlignment, offset: Double, seekHold: SeekHold
    ) {
        let line = SungText(text, words: words)
        let behind = SungText(background, words: backgroundWords)
        self.line = line
        self.behind = behind
        hasBackground = !background.isEmpty
        self.alignment = alignment
        self.offset = offset
        end = max(line.end, behind.end)
        self.seekHold = seekHold
    }

    var body: some View {
        let cutoff = end + Self.finishGrace
        Playhead(interval: 1.0 / 30, held: finished, seekHold: seekHold) { time in
            let at = time - offset
            VStack(alignment: alignment, spacing: 4) {
                line.at(at)
                    .scaledFont(22, weight: .bold)
                    .foregroundStyle(theme.text)
                if hasBackground {
                    behind.at(at)
                        .scaledFont(18, weight: .bold)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .onChange(of: at >= cutoff, initial: true) { _, done in finished = done }
        }
        .onChange(of: app.player.lastSeek) { _, seek in finished = seek.to - offset >= cutoff }
        .onChange(of: app.player.presentations) { finished = false }
        .onChange(of: offset) { finished = seekHold.time(for: app.player) - offset >= cutoff }
        .onChange(of: end) { finished = seekHold.time(for: app.player) - offset >= cutoff }
    }
}

private struct InterludeDotsView: View {
    private static let finishGrace = 0.25

    let interlude: Range<Double>
    let offset: Double
    let seekHold: SeekHold

    @Environment(AppModel.self) private var app
    @State private var finished = false

    var body: some View {
        let span = interlude.upperBound - interlude.lowerBound
        let cutoff = interlude.upperBound + Self.finishGrace
        Playhead(interval: 1.0 / 30, held: finished, seekHold: seekHold) { time in
            let at = time - offset
            InterludeDots(filled: span > 0 ? (at - interlude.lowerBound) / span * 3 : 3)
                .onChange(of: at >= cutoff, initial: true) { _, done in finished = done }
        }
        .onChange(of: app.player.lastSeek) { _, seek in finished = seek.to - offset >= cutoff }
        .onChange(of: app.player.presentations) { finished = false }
        .onChange(of: offset) { finished = seekHold.time(for: app.player) - offset >= cutoff }
        .onChange(of: interlude) { finished = seekHold.time(for: app.player) - offset >= cutoff }
    }
}

/// Three dots lighting in turn as `filled` runs from 0 to 3
private struct InterludeDots: View {
    let filled: Double

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            dot(0)
            dot(1)
            dot(2)
        }
        .frame(height: 28)
    }

    private func dot(_ index: Double) -> some View {
        Circle()
            .fill(theme.text)
            .opacity(SungFill.dim + (1 - SungFill.dim) * min(max(filled - index, 0), 1))
            .frame(width: 10, height: 10)
    }
}
