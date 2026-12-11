import SwiftUI
import YTMCore

/// Above the lines, so it doesn't scroll away
struct LyricsOptions: View {
    /// Every source's lyrics, and the song they were found for
    typealias Sources = (id: String, found: [LyricsSource: Lyrics])

    let lyrics: Lyrics
    /// From the lyrics or the phone
    let romanises: Bool, translates: Bool
    /// Asked for only once the sources are opened
    @Binding var sources: Sources?
    /// Picking lines to share, which Share starts and ends
    let sharing: Bool
    let share: () -> Void

    @Environment(AppModel.self) private var app
    @State private var choosingSource = false
    /// Held from the tap, so a song changing under the sheet can't take its pick
    @State private var searching: Track?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if choosingSource { sourceChoices } else { options }
            }
            .padding(.horizontal, NowPlayingScreen.padding)
        }
        // Else it draws under the Duo's status column
        .clipped()
        .padding(.top, 4)
        .sheet(item: $searching) { song in
            LyricsSearchSheet(song: song) { result in
                choosingSource = false
                app.player.pickLyrics(result, for: song.id)
            }
            .preferredColorScheme(app.theme.colorScheme)
            .cappedTypeSize()
        }
    }

    /// A timing in seconds to a tenth, signed unless zero
    static func timing(_ seconds: Double) -> LocalizedStringResource {
        "\(seconds.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false)))) s"
    }

    @ViewBuilder
    private var options: some View {
        let settings = app.settings
        let pick = app.player.lyricsPick
        if romanises {
            Pill(title: "Romanisation", active: settings.value.lyricsRomanisation, compact: true) {
                settings.value.lyricsRomanisation.toggle()
            }
        }
        if translates {
            let translation = settings.value.lyricsTranslation
            // Steps off, under each line, then in place of it
            Pill(title: translation == .only ? "Translation only" : "Translation", active: translation != .off, compact: true) {
                settings.value.lyricsTranslation = switch translation {
                case .off: .under
                case .under: .only
                case .only: .off
                }
            }
        }
        Pill(title: pick.source.map { "\($0.name)" } ?? "Source", active: pick.source != nil, compact: true) { choosingSource = true }
        if lyrics.isSynced {
            let offset = Self.timing(pick.seconds)
            Pill(title: "Earlier", active: false, compact: true) { time { $0 - 1 } }
                .buttonRepeatBehavior(.enabled)
            Pill(title: offset, active: pick.tenths != 0, compact: true) { time { _ in 0 } }
                .accessibilityLabel("Reset timing")
                .accessibilityValue(Text(plain: offset))
            Pill(title: "Later", active: false, compact: true) { time { $0 + 1 } }
                .buttonRepeatBehavior(.enabled)
        }
        // Not over the message shown where a source has none
        if case .loaded = app.player.lyrics {
            // Lyrics of only breaks have nothing to pick
            if lyrics.lines.contains(where: { !Lyrics.isBreak($0) }) {
                Pill(title: "Share", active: sharing, compact: true, action: share)
            }
            // Your file's lyrics are yours to fix
            if LyricsSource(of: lyrics) != nil {
                Pill(title: "Wrong lyrics", active: false, compact: true) { app.player.reportWrongLyrics() }
                    .accessibilityLabel("Report wrong lyrics")
            }
        }
    }

    @ViewBuilder
    private var sourceChoices: some View {
        let pick = app.player.lyricsPick
        Pill(title: "Back", active: false, compact: true) { choosingSource = false }
        Pill(title: "Search for lyrics", active: pick.record != nil, compact: true) { searching = app.player.current }
        if let sources, sources.id == app.player.current?.id {
            Pill(title: "Automatic", active: pick.source == nil, compact: true) { choose(nil, from: sources) }
            ForEach(LyricsSource.allCases.filter { sources.found[$0] != nil || $0 == pick.source }, id: \.self) { source in
                Pill(title: "\(source.name)", active: pick.source == source, compact: true) { choose(source, from: sources) }
            }
        } else {
            Spinner(size: 32)
                .task {
                    guard let id = app.player.current?.id else { return }
                    let found = await app.player.lyricsSources()
                    // Gone back before every site answered, so what came is partial
                    guard !Task.isCancelled else { return }
                    sources = (id, found)
                }
        }
    }

    private func choose(_ source: LyricsSource?, from sources: Sources) {
        choosingSource = false
        app.player.pickLyrics(source, found: source.flatMap { sources.found[$0] }, for: sources.id)
    }

    /// Reads the model's timing, as a held press repeats before the view redraws
    private func time(_ change: (Int) -> Int) {
        guard let id = app.player.current?.id else { return }
        app.player.setLyricsTiming(tenths: change(app.player.lyricsPick.tenths), for: id)
    }
}
