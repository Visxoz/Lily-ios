import SwiftUI
import YTMCore
import YTMPlayback

/// The line being sung, under the title, a tap opens the lyrics. Laid out while they load, so the artwork keeps its size.
struct LyricPeek: View {
    let open: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.offPage) private var offPage
    @State private var current: Int?
    @State private var seekHold = SeekHold()
    @State private var phone = PhoneLyrics()

    var body: some View {
        let title = PanelTab.lyricsTitle(episode: false)
        let lyrics: Lyrics? = if case .loaded(let loaded) = app.player.lyrics { loaded } else { nil }
        // Untimed lyrics have no line to follow, so the row just leads to them
        let translating = app.lyricsTranslation != .off
        let made = lyrics.flatMap { phone.made(for: $0.lines) }
        let sung = lyrics?.peekLine(at: current, translations: translating ? lyrics?.translations(or: made) ?? [] : [])
        let line = lyrics.map { _ in sung ?? String(localized: title) }
        Button(action: open) {
            HStack(spacing: 6) {
                IconView(icon: .lyrics, size: 16, colour: theme.textSecondary)
                Text(verbatim: line ?? " ")
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
                IconView(icon: .chevron, size: 16, colour: theme.textDim)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale(scale: 0.98))
        .opacity(line == nil ? 0 : 1)
        .disabled(line == nil)
        .animation(Theme.fast, value: line)
        .accessibilityHidden(line == nil)
        .accessibilityLabel(Text(plain: title))
        // The note says nothing read aloud
        .accessibilityValue(Text(verbatim: sung == Lyrics.breakNote ? "" : sung ?? ""))
        .background {
            if let lyrics, lyrics.isSynced {
                // Sleeps until the next line starts, so nothing redraws in between
                MarkerClock(rows: .lyrics(lyrics, offset: app.player.lyricsOffset), seekHold: seekHold) { line in
                    if line != current { current = line }
                }
                // Not while off page, as the lyrics panel would be translating the same lines
                .phoneLyrics(
                    phone, made: made, for: lyrics, id: app.player.current?.id, showsOptions: false,
                    translating: translating && !offPage, romanising: false
                )
            }
        }
    }
}
