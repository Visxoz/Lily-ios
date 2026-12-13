import SwiftUI
import YTMCore

/// The player loads lyrics only while this shows, which Now Playing tells it.
struct LyricsPanel: View {
    /// Toggled from the panel's header, always shown when stood
    let showsOptions: Bool
    /// For a pull down past the top of the lines.
    let close: () -> Void

    @Environment(AppModel.self) private var app
    /// Here rather than in the options, which go while a pick reloads the lyrics
    @State private var sources: LyricsOptions.Sources?
    @State private var phone = PhoneLyrics()

    var body: some View {
        let player = app.player
        let settings = app.settings.value
        Group {
            switch player.lyrics {
            // An episode never has lyrics
            case _ where player.current?.isEpisode == true:
                ChaptersPanel(close: close)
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
                let made = phone.made(for: lyrics.lines)
                LyricsLines(lyrics: lyrics, phone: made, showsOptions: showsOptions, sources: $sources, close: close)
                    .phoneLyrics(
                        phone, made: made, for: lyrics, id: player.current?.id, showsOptions: showsOptions,
                        translating: settings.lyricsTranslation != .off, romanising: settings.lyricsRomanisation
                    )
            case .idle, .unavailable, .failed:
                // Options always show here, the only way to another source or Automatic
                LyricsLines(
                    lyrics: Lyrics(lines: [player.lyrics.message ?? ""]), phone: nil,
                    showsOptions: player.lyrics == .unavailable, sources: $sources, close: close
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
    /// The phone's translation and romanisation, for lyrics lacking their own
    let phone: PhoneLyrics.Made?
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
    /// The run picked to share in original indices, nil when not picking
    @State private var picked: ClosedRange<Int>?
    /// The share sheet is on its way, its artwork maybe still loading
    @State private var opening = false
    @Environment(\.layoutDirection) private var layoutDirection

    private static let resumeAfter = Duration.seconds(3)
    private static let margin: CGFloat = 16
    /// Room under the last line for the share bar
    private static let barRoom: CGFloat = 64
    /// Taller than a line, so lines fade before the edge
    private static let topFadeHeight: CGFloat = 48
    private static let topFade = LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
    /// Hebrew, Arabic, Syriac, Thaana, N'Ko and their presentation forms
    private static let rightToLeftScripts: [ClosedRange<UInt32>] = [0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFC]
    /// Seconds a break must last for dots, as many files put a brief blank line between stanzas
    private static let minimumInterlude = 4.0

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

    /// A synced break's span to the next line, which its dots fill across
    private func interlude(at index: Int) -> Range<Double>? {
        guard lyrics.isSynced, Lyrics.isBreak(lyrics.lines[index]),
            !lyrics.hasBackground || Lyrics.isBreak(lyrics.background[index])
        else { return nil }
        let start = lyrics.starts[index]
        let end = index + 1 < lyrics.starts.count ? lyrics.starts[index + 1] : lyrics.lineEnd(index)
        return end - start >= Self.minimumInterlude ? start..<end : nil
    }

    var body: some View {
        let settings = app.settings.value
        let romanised = settings.lyricsRomanisation ? lyrics.romanised(or: phone) : []
        let translations = settings.lyricsTranslation != .off ? lyrics.translations(or: phone) : []
        VStack(spacing: 0) {
            if showsOptions {
                LyricsOptions(
                    lyrics: lyrics, romanises: lyrics.isRomanised || phone?.romaniser != nil,
                    translates: lyrics.hasTranslations || phone?.pair != nil, sources: $sources, sharing: picked != nil || opening,
                    share: togglePicking
                )
            }
            lines(
                romanised: romanised, translations: translations, translatedOnly: settings.lyricsTranslation == .only,
                offset: app.player.lyricsOffset
            )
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
        .onChange(of: translations.isEmpty ? .off : settings.lyricsTranslation) { glide() }
        // Another source's lyrics under the same song, so the run no longer fits
        .onChange(of: lyrics) { picked = nil }
    }

    /// `offset` moves the lines later, earlier below zero
    private func lines(romanised: [String], translations: [String], translatedOnly: Bool, offset: Double) -> some View {
        let synced = lyrics.isSynced
        let wordSynced = lyrics.isWordSynced
        let background = lyrics.hasBackground
        let backgroundWordSynced = lyrics.isBackgroundWordSynced
        // From the lines shown; the body redraws once a line, not with the playhead
        let rightToLeft = Self.readsRightToLeft(translatedOnly && !translations.isEmpty ? translations : lyrics.lines)
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(lyrics.lines.indices, id: \.self) { index in
                    let translation = translations.isEmpty ? "" : translations[index]
                    // A line without one keeps the original, a swapped one lights whole as the timed words are the original
                    let swapped = translatedOnly && !translation.isEmpty
                    // Picking stills the clock's fill and lights the picked lines alone
                    let sung = picked == nil && index == current
                    let isPicked = picked?.contains(index) == true && !Lyrics.isBreak(lyrics.lines[index])
                    LyricLine(
                        text: swapped ? translation : lyrics.lines[index],
                        words: !swapped && wordSynced && sung ? lyrics.words[index] : [],
                        romanised: swapped || romanised.isEmpty ? "" : romanised[index],
                        translation: swapped ? "" : translation,
                        background: background ? lyrics.background[index] : "",
                        backgroundWords: backgroundWordSynced && sung ? lyrics.backgroundWords[index] : [],
                        trailing: lyrics.trailing.contains(index),
                        interlude: interlude(at: index),
                        lit: picked == nil ? !synced || index == current : isPicked,
                        // Only the lit line fills by the clock, so a nudge redraws it alone
                        offset: sung ? offset : 0
                    )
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
                let translatedHere = !lyrics.hasTranslations && translations.contains { !$0.isEmpty }
                if !lyrics.source.isEmpty || translatedHere {
                    VStack(alignment: .leading, spacing: 0) {
                        // Stored in English, compared and saved
                        if lyrics.source == Lyrics.fromFile {
                            Text("From your file")
                        } else if lyrics.source.hasPrefix("Source: ") {
                            Text("Source: \(String(lyrics.source.dropFirst("Source: ".count)))")
                        } else if !lyrics.source.isEmpty {
                            Text(lyrics.source)
                        }
                        if translatedHere { Text("Translated on this phone") }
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
            .environment(\.layoutDirection, rightToLeft ? .rightToLeft : layoutDirection)
        }
        .contentMargins(.bottom, picked == nil ? 0 : Self.barRoom, for: .scrollContent)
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

    /// From the line sung, or the middle one once scrolled away, a second tap ends it
    private func togglePicking() {
        guard !opening else { return }
        guard picked == nil else { return endPicking() }
        let start = lyrics.pickStart(at: (following ? current : nil) ?? position.viewID(type: Int.self) ?? current)
        withAnimation(Theme.fast) { picked = start.map { $0...$0 } }
        if picked != nil { AccessibilityNotification.Announcement(String(localized: "Pick up to five lines")).post() }
    }

    private func endPicking() {
        withAnimation(Theme.fast) { picked = nil }
        following = true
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
        guard following, picked == nil, let current else { return }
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
                .onChange(of: lyrics.lineIndex(at: player.currentTime, offset: offset), initial: true) { _, line in changed(line) }
        }
        // A seek lights its line whatever the pause.
        .onChange(of: player.lastSeek) { _, seek in changed(lyrics.lineIndex(at: seek.to, offset: offset)) }
    }
}

private struct LyricLine: View {
    let text: String
    /// Filled in as sung on the line being sung word by word; empty on the others.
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

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let edge: Alignment = trailing ? .trailing : .leading
        VStack(alignment: edge.horizontal, spacing: 4) {
            Group {
                if let interlude {
                    // Only the lit break fills, and without motion it simply lights
                    Group {
                        if lit, !reduceMotion {
                            Playhead(interval: 1.0 / 30) { time in
                                dots(filled: (time - offset - interlude.lowerBound) / (interlude.upperBound - interlude.lowerBound) * 3)
                            }
                        } else {
                            dots(filled: 3)
                        }
                    }
                    // One element for the dots, so VoiceOver can still reach the break to seek; outside the clock
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Instrumental")
                } else if words.isEmpty, backgroundWords.isEmpty {
                    sung(Text(text), Text(background))
                } else {
                    let line = SungText(text, words: words), behind = SungText(background, words: backgroundWords)
                    // 30 fps is smooth at half the redraws, one clock for both
                    Playhead(interval: 1.0 / 30) { time in
                        VStack(alignment: edge.horizontal, spacing: 4) { sung(line.at(time - offset), behind.at(time - offset)) }
                    }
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

    @ViewBuilder private func sung(_ line: some View, _ behind: some View) -> some View {
        line
            .scaledFont(22, weight: .bold)
            .foregroundStyle(theme.text)
        if !background.isEmpty {
            behind
                .scaledFont(18, weight: .bold)
                .foregroundStyle(theme.textSecondary)
        }
    }

    /// Three dots lighting in turn as `filled` runs from 0 to 3
    private func dots(filled: Double) -> some View {
        HStack(spacing: 8) {
            ForEach(0..<3, id: \.self) { dot in
                Circle()
                    .fill(theme.text)
                    .opacity(SungFill.dim + (1 - SungFill.dim) * min(max(filled - Double(dot), 0), 1))
                    .frame(width: 10, height: 10)
            }
        }
        .frame(height: 28)
    }

    private func extra(_ text: String) -> some View {
        Text(verbatim: text)
            .scaledFont(16, weight: .semibold)
            .foregroundStyle(theme.textSecondary)
    }
}
