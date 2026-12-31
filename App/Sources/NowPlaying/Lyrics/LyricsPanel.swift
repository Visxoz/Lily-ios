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
                // A source with none always shows the options, the only way to another or back to Automatic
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
                    translates: lyrics.hasTranslations || phone?.pairs.isEmpty == false, sources: $sources, sharing: picked != nil || opening,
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
        .onScrollPhaseChange { _, new in
            follow.scrolled(new, after: Self.resumeAfter) { glide() }
        }
        .closesPulledPastTop(close)
        .background {
            if synced {
                MarkerClock(rows: .lyrics(lyrics, offset: offset), seekHold: seekHold) { line in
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
        let seeks = player.lastSeek.count
        player.seek(to: max(0, lyrics.starts[index] + offset))
        // A Jam guest's waits on the host, or is turned down
        guard player.lastSeek.count != seeks else { return }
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

    /// Glides the lit line to the middle, or back to the top before the first, unless the user has the list or is picking
    private func glide() {
        guard follow.following, picked == nil, lyrics.isSynced else { return }
        withAnimation(.easeOut(duration: 0.5)) {
            if let current { position.scrollTo(id: current, anchor: .center) } else { position.scrollTo(edge: .top) }
        }
    }
}
