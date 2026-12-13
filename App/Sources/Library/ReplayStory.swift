import SwiftUI
import YTMCore
import YTMPlayback

/// A year's Replay a page at a time, tapped through or left to run
struct ReplayStory: View {
    static let pageTime: TimeInterval = 6
    private static let top = 5
    /// Longer is a hold, which only pauses
    private static let tapTime: TimeInterval = 0.3

    private enum Page {
        case minutes
        case topSong
        case songs
        case artist
        case artists
        case albums
        case month
        case summary
    }

    /// Frozen on open, so plays landing meanwhile move no page and body never rebuilds slices
    private struct Snapshot {
        let summary: ReplaySummary
        let months: [Int]
        let pages: [Page]
        let topSongs: [Card]
        let topArtists: [Card]
        let topAlbums: [Card]
    }

    /// Only horizontal bounds matter for taps, so slide-up animation fires no change
    private nonisolated struct HorizontalSpan: Equatable {
        let minX: CGFloat
        let width: CGFloat
    }

    /// Kept outside @State observation so geometry and press timing trigger no redraws
    private final class GestureBox {
        var minX: CGFloat = 0
        var width: CGFloat = 0
        var pressed = Date.now
    }

    /// Restarted by any reset of the page time, even one keeping the page
    private struct Countdown: Equatable {
        let since: Date
        let running: Bool
    }

    let year: Int

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// As it opened, so plays landing meanwhile move no page
    @State private var frozen: Snapshot
    @State private var artwork: CGImage?
    @State private var mesh: [RGB]?
    @State private var page = 0
    @State private var held = false
    /// Reset by SwiftUI should the system take the touch, which never ends the drag
    @GestureState private var touching = false
    /// On this page before the last pause
    @State private var shown: TimeInterval = 0
    /// When the page last ran on
    @State private var since = Date.now
    /// Running as the bar and countdown see it, changed only with shown and since so no frame mixes old and new
    @State private var ticking = false
    @State private var isWide = false
    @State private var gesture = GestureBox()

    init(year: Int, summary: ReplaySummary, replay: ReplayStore) {
        self.year = year
        let months = replay.stats.minutesByMonth(of: year)
        _frozen = State(initialValue: Snapshot(
            summary: summary,
            months: months,
            pages: Self.pages(summary, months: months),
            topSongs: summary.songs.prefix(Self.top).map(Card.init(song:)),
            topArtists: Array(summary.artists.prefix(Self.top)),
            topAlbums: Array(summary.albums.prefix(Self.top))
        ))
    }

    var body: some View {
        let theme = LyricCard.theme
        let pages = frozen.pages
        let last = pages.count - 1
        let running = !held && !voiceOver && scenePhase == .active && page < last
        let column = ZStack {
            content(pages[page])
                .frame(maxWidth: 560, maxHeight: .infinity)
                .id(page)
                .transition(.opacity)
        }
        .padding(.horizontal, 24)
        .onGeometryChange(for: HorizontalSpan.self) { proxy in
            let frame = proxy.frame(in: .global)
            return HorizontalSpan(minX: frame.minX, width: frame.width)
        } action: { span in
            gesture.minX = span.minX
            gesture.width = span.width
        }
        // Not a Group, so a change of layout restarts no task below
        ZStack {
            // Only a fold needs it off centre, a landscape iPad centres it
            if #available(iOS 27.1, *), app.hasHinge, Fold.isSplit(sizeClass, isWide: isWide) {
                // To one side of the fold, the other left to the colours
                ArrangementView { column } secondary: { Color.clear }
                    .arrangementViewStyle(.split)
            } else {
                column
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 64)
        .padding(.bottom, 24)
        .contentShape(Rectangle())
        .gesture(steps(count: pages.count))
        .onChange(of: touching) { _, touching in
            if !touching, held { held = false }
        }
        // Each pause folds the time run into `shown`
        .onChange(of: running, initial: true) { _, running in
            if running { since = .now } else if ticking { shown += Date.now.timeIntervalSince(since) }
            ticking = running
        }
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { isWide = $0 }
        // Siri or a change of account moves the app on behind it
        .onChange(of: app.tab) { dismiss() }
        .overlay(alignment: .top) {
            HStack(spacing: 12) {
                ReplayStoryBar(count: pages.count, page: page, since: ticking ? since : nil, shown: page == last ? Self.pageTime : shown)
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: go(to: page + 1, of: pages.count)
                        case .decrement: go(to: page - 1, of: pages.count)
                        @unknown default: break
                        }
                    }
                IconButton(icon: .close, size: 40, iconSize: 22, colour: theme.text) { dismiss() }
                    .accessibilityLabel("Close")
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .padding(.top, 8)
        }
        .background {
            Group {
                if let mesh { ArtworkMesh(mesh: mesh) } else { theme.panel }
            }
            .ignoresSafeArea()
        }
        .environment(\.theme, theme)
        .preferredColorScheme(.dark)
        .cappedTypeSize()
        .task { await load() }
        .task(id: Countdown(since: since, running: ticking)) {
            guard ticking else { return }
            try? await Task.sleep(for: .seconds(max(0, Self.pageTime - shown)))
            if !Task.isCancelled { go(to: page + 1, of: pages.count) }
        }
    }

    @ViewBuilder
    private func content(_ page: Page) -> some View {
        switch page {
        case .minutes:
            StoryMinutes(year: year, minutes: frozen.summary.minutes)
        case .topSong:
            if let song = frozen.summary.songs.first { StoryTopSong(track: song, plays: frozen.summary.topSongPlays) }
        case .songs:
            StoryRanked(title: "Top songs", cards: frozen.topSongs)
        case .artist:
            if let artist = frozen.summary.artists.first { StoryTopArtist(artist: artist) }
        case .artists:
            StoryRanked(title: "Top artists", cards: frozen.topArtists)
        case .albums:
            StoryRanked(title: "Top albums", cards: frozen.topAlbums)
        case .month:
            StoryMonths(year: year, minutes: frozen.months)
        case .summary:
            StorySummary(year: year, summary: frozen.summary, artwork: artwork, mesh: mesh)
        }
    }

    /// Each only with something to show, the summary always last
    private static func pages(_ summary: ReplaySummary, months: [Int]) -> [Page] {
        let shown: [(page: Page, has: Bool)] = [
            (.minutes, summary.minutes > 0),
            (.topSong, !summary.songs.isEmpty),
            // One alone is the top song again
            (.songs, summary.songs.count > 1),
            (.artist, !summary.artists.isEmpty),
            (.artists, summary.artists.count > 1),
            (.albums, !summary.albums.isEmpty),
            (.month, months.contains { $0 > 0 }),
        ]
        return shown.filter { $0.has }.map { $0.page } + [.summary]
    }

    /// The column's left third back, the rest of it on, a hold pauses and a swipe down closes
    private func steps(count: Int) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($touching) { _, touching, _ in touching = true }
            .onChanged { _ in
                // Once a press, not on every move
                guard !held else { return }
                gesture.pressed = .now
                held = true
            }
            .onEnded { drag in
                // Not `drag.time`, a still finger's is when it landed
                let tapped = Date.now.timeIntervalSince(gesture.pressed) < Self.tapTime
                held = false
                let move = drag.translation
                let minX = gesture.minX
                let width = gesture.width
                if move.height > 80, move.height > abs(move.width) {
                    dismiss()
                } else if tapped, abs(move.width) < 10, abs(move.height) < 10, minX...(minX + width) ~= drag.location.x {
                    go(to: drag.location.x < minX + width / 3 ? page - 1 : page + 1, of: count)
                }
            }
    }

    /// Kept within the pages, back on the first starts it again
    private func go(to index: Int, of count: Int) {
        withAnimation(reduceMotion ? nil : Theme.normal) { page = min(max(index, 0), count - 1) }
        shown = 0
        since = .now
    }

    /// The top song's small artwork for the card and its colours behind
    private func load() async {
        guard let image = await LyricCard.artwork(frozen.summary.songs.first?.thumbnail), !Task.isCancelled else { return }
        artwork = image
        let colours = await ArtworkColours.of(image)
        withAnimation(reduceMotion ? nil : Theme.normal) { mesh = colours.mesh }
    }
}
