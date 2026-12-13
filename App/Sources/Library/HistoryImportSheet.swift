import Observation
import SwiftUI
import UniformTypeIdentifiers
import YTMCore
import YTMPlayback

/// Brings listening from Spotify, Google Takeout or Last.fm into Replay
struct ImportHistoryRow: View {
    @Environment(AppModel.self) private var app
    @State private var choosing = false
    @State private var picking = false
    @State private var lastFM = false

    /// Spotify's files run to about 12 MB, Takeout's grow with years of YouTube
    nonisolated private static let maxBytes = 64_000_000

    var body: some View {
        SettingRow(label: "Import listening history", detail: "From Spotify, Google Takeout or Last.fm.") {
            PillButton(title: "Import", small: true) {
                Task {
                    let connected = await ScrobbleService.lastFM.username != nil
                    lastFM = ScrobbleService.lastFM.isAvailable && connected
                    choosing = true
                }
            }
            .accessibilityLabel("Import listening history")
        }
        .padding(.horizontal, Metrics.pagePadding)
        // So the choice points at it
        .confirmationDialog("Import listening history", isPresented: $choosing, titleVisibility: .visible) {
            Button("From Spotify or Google files") { picking = true }
            if lastFM {
                Button("From Last.fm") { app.sheet = .importHistory(HistoryImport(history: nil)) }
            }
        } message: {
            Text("Pick the files of Spotify's extended streaming history, or watch-history.json from a Google Takeout saved as JSON.")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.json], allowsMultipleSelection: true) { result in
            Task { await open(result) }
        }
    }

    private func open(_ picked: Result<[URL], any Error>) async {
        do {
            guard let history = try await Self.read(picked.get()) else { return app.showToast("Found no listening history in those files") }
            app.sheet = .importHistory(HistoryImport(history: history))
        } catch {
            app.showToast("\(sentence(for: error))")
        }
    }

    /// Files of another kind or source than the first are passed over
    @concurrent
    private static func read(_ urls: [URL]) async throws -> ListeningHistory? {
        var history = ListeningHistory()
        for url in urls {
            // Each file let go before the next, an export runs to several
            try autoreleasepool {
                guard let data = try PickedFile.data(at: url, limit: maxBytes) else {
                    throw YTMError(.refused, String(localized: "\u{201C}\(url.lastPathComponent)\u{201D} is too big to read."))
                }
                _ = history.read(data)
            }
        }
        return history.isEmpty ? nil : history
    }
}

/// Hashed by `id` alone, so its plays never are
nonisolated struct HistoryImport: Hashable {
    let id = UUID()
    /// Nil to read the connected Last.fm account's scrobbles
    let history: ListeningHistory?

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Finds the songs while open, so closing adds nothing
struct HistoryImportSheet: View {
    let request: HistoryImport

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var reading = HistoryReading()

    var body: some View {
        if case .ready(let history, let rows) = reading.phase {
            HistoryMatches(history: history, rows: rows)
        } else {
            NavigationStack {
                status.sheetChrome("Import history", dismiss: dismiss, theme: theme)
            }
            .task(id: reading.attempt) { await reading.read(request, replay: app.player.replay) }
        }
    }

    @ViewBuilder private var status: some View {
        switch reading.phase {
        case .reading(let page, let pages):
            VStack(spacing: 16) {
                Spinner(size: 32)
                if pages > 1 { Text("Read \(page) of \(pages) pages from Last.fm").settingNote() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            PageStatus(phase: .failed(message: message) { reading.attempt += 1 }, tint: nil)
        case .empty, .ready:
            PageStatus(phase: .empty("Nothing new to add. Replay has these plays already, or they're older than it keeps."), tint: nil)
        }
    }
}

/// A class, so Last.fm's pages update it as they come
@Observable
private final class HistoryReading {
    enum Phase {
        case reading(page: Int, pages: Int)
        case failed(String)
        case empty
        /// The songs to search, most played first
        case ready(ListeningHistory, rows: [ImportRow])
    }

    var phase = Phase.reading(page: 0, pages: 0)
    /// Bumped by Try again
    var attempt = 0

    func read(_ request: HistoryImport, replay: ReplayStore) async {
        phase = .reading(page: 0, pages: 0)
        await replay.load()
        let stats = replay.stats
        let calendar = Calendar.autoupdatingCurrent
        do {
            var history = request.history
            // No window once Lily's own plays reach back past the months Replay keeps
            if history == nil, let window = stats.scrobbleWindow(now: .now, calendar: calendar) {
                history = try await ScrobbleService.lastFM.scrobbles(in: window) { @MainActor [weak self] page, pages in
                    self?.phase = .reading(page: page, pages: pages)
                }
            }
            let ranked = await offMain { [history] in history.map { stats.importable($0, calendar: calendar) } }
            if let ranked, !ranked.isEmpty {
                phase = .ready(ranked, rows: Array(ranked.songs.prefix(ranked.searched)))
            } else {
                phase = .empty
            }
        } catch is CancellationError {
            return
        } catch {
            phase = .failed(sentence(for: error))
        }
    }
}

private struct HistoryMatches: View {
    let history: ListeningHistory
    let rows: [ImportRow]

    @Environment(AppModel.self) private var app
    @State private var matches = Matches()
    @State private var choosing: ImportChoice?

    var body: some View {
        ImportSheet(title: "Import history", confirm: "Add", matches: matches, rows: { rows }, action: add) {
            ImportStatus(cut: false, count: rows.count, matches: matches)
            if history.source != .spotify {
                Text("These don't say how long you listened, so each play counts the whole song.")
                    .settingNote()
                    .padding(.horizontal, Metrics.pagePadding)
                    .padding(.bottom, 12)
            }
            ForEach(rows.indices, id: \.self) { index in
                MatchRow(
                    index: index, track: rows[index].track, row: rows[index], matches: matches,
                    choose: { choosing = ImportChoice(id: index) }
                )
            }
        }
        .modifier(SongPicking(choosing: $choosing, matches: matches, rows: { rows }, track: { rows[$0].track }))
    }

    /// Songs not found still add their time
    private func add() {
        var songs: [ImportRow: Track] = [:]
        for (index, row) in rows.enumerated() { songs[row] = matches.song(at: index, row) }
        Task { [app, history, songs, replay = app.player.replay] in
            let message: LocalizedStringResource = switch await replay.add(history, songs: songs) {
            case true?: "Added to Replay"
            case false?: "Nothing new to add"
            case nil: "Replay can't be changed until the phone is unlocked"
            }
            app.showToast(message)
        }
    }
}
