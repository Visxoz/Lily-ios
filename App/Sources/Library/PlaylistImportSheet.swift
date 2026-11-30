import Observation
import SwiftUI
import YTMCore

/// Finds a file's songs while open, so closing makes no playlist
struct PlaylistImportSheet: View {
    let file: PlaylistFile

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var name: String
    @State private var matches = Matches()

    init(file: PlaylistFile) {
        self.file = file
        _name = State(initialValue: file.name)
    }

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    TextField("Name", text: $name)
                        .scaledFont(16, weight: .semibold)
                        .foregroundStyle(theme.text)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: Theme.panelRadius).fill(theme.elevated))
                        .padding(.horizontal, Metrics.pagePadding)
                    ImportStatus(cut: file.cut, count: file.rows.count, matches: matches)
                        .padding(.horizontal, Metrics.pagePadding)
                        .padding(.vertical, 12)
                    ForEach(file.rows.indices, id: \.self) { index in
                        MatchRow(index: index, row: file.rows[index], matches: matches)
                    }
                }
            }
            .background(theme.menu)
            .navigationTitle("Import playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                        .tint(theme.text)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: create)
                        .disabled(matches.songs?.isEmpty != false || title.isEmpty)
                }
            }
        }
        // A stray swipe would lose a long search, the close button still works
        .interactiveDismissDisabled(matches.songs == nil)
        .task(id: matches.attempt) { await matches.search(file.rows, api: app.api) }
    }

    private func create() {
        guard let songs = matches.songs else { return }
        dismiss()
        app.savePlaylist { [player = app.player, title] in await player.savePlaylist(title, songs: songs) }
    }
}

/// Own views, so each answer redraws only them
private struct ImportStatus: View {
    let cut: Bool
    let count: Int
    let matches: Matches

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if cut {
                Text("Only the first \(ImportRow.maxRows) songs are here, as many as a playlist holds.")
            }
            if let songs = matches.songs {
                Text(songs.isEmpty ? "No songs to add" : "\(songs.count) songs will be added")
                if !matches.failed.isEmpty {
                    Text("Couldn't search for \(matches.failed.count) songs. YouTube may be busy or you may be offline.")
                    PillButton(title: "Retry", small: true) { matches.attempt += 1 }
                }
            } else {
                Text("Matched \(matches.matched) of \(count)")
            }
        }
        .settingNote()
    }
}

private struct MatchRow: View {
    let index: Int
    let row: ImportRow
    let matches: Matches

    var body: some View {
        let song = row.videoId == nil ? matches.found[row] : row.track
        let found = state(matched: song != nil)
        let shown = song ?? row.track
        TrackRowLabel(
            track: shown, number: index + 1, numbered: false, dimmed: song == nil,
            note: found == .matched || found == .searching ? nil : String(localized: found.label)
        )
        .padding(.horizontal, Metrics.pagePadding)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([shown.title, shown.artistNames].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityValue(Text(plain: found.label))
    }

    private func state(matched: Bool) -> RowState {
        if matched { return .matched }
        if matches.missed.contains(row) { return .noMatch }
        return matches.failed.contains(row) ? .failed : .searching
    }
}

private enum RowState {
    case matched, noMatch, failed, searching

    var label: LocalizedStringResource {
        switch self {
        case .matched: "Matched"
        case .noMatch: "No match"
        case .failed: "Couldn't search"
        case .searching: "Searching"
        }
    }
}

/// A class, so answers change collections in place
@Observable
private final class Matches {
    var found: [ImportRow: Track] = [:]
    var missed: Set<ImportRow> = []
    var failed: Set<ImportRow> = []
    var matched = 0
    /// Bumped by Retry, which searches only failed rows
    var attempt = 0
    /// Unique songs in file order, set when searching ends
    var songs: [Track]?

    func search(_ rows: [ImportRow], api: YTMusic) async {
        let asked = attempt == 0 ? rows : rows.filter(failed.contains)
        if attempt == 0 { matched = rows.count(where: { $0.videoId != nil }) }
        failed = []
        songs = nil
        let copies = Dictionary(asked.lazy.map { ($0, 1) }, uniquingKeysWith: +)
        await api.findSongs(for: asked) { @MainActor [self] answered, match in
            switch match {
            case .song(let track):
                for row in answered {
                    found[row] = track
                    matched += copies[row] ?? 1
                }
            case .none:
                missed.formUnion(answered)
            case .failed:
                failed.formUnion(answered)
            }
        }
        guard !Task.isCancelled else { return }
        // YouTube refuses a song already in the playlist
        var added = Set<String>()
        songs = rows.compactMap { $0.videoId == nil ? found[$0] : $0.track }.filter { added.insert($0.id).inserted }
    }
}
