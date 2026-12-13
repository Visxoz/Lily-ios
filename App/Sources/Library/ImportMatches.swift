import Observation
import SwiftUI
import YTMCore

/// An import sheet's frame, searching while open
struct ImportSheet<Content: View>: View {
    let title: LocalizedStringResource
    let confirm: LocalizedStringResource
    /// Besides having songs to add
    var ready = true
    let matches: Matches
    /// Nil for one never searched, which only a hand pick matches, read only when searching so a redraw copies none
    let rows: () -> [ImportRow?]
    let action: () -> Void
    @ViewBuilder let content: Content

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    content
                }
            }
            .sheetChrome(title, dismiss: dismiss, theme: theme)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirm) {
                        dismiss()
                        action()
                    }
                    .disabled(matches.songs?.isEmpty != false || !ready)
                }
            }
        }
        // A stray swipe would lose a long search or hand picks, the close button still works
        .interactiveDismissDisabled(matches.songs == nil || !matches.chosen.isEmpty)
        .task(id: matches.attempt) { await matches.search(rows(), api: app.api) }
    }
}

/// Own views, so each answer redraws only them
struct ImportStatus: View {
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
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.vertical, 12)
    }
}

struct MatchRow: View {
    let index: Int
    /// As the file has it
    let track: Track
    /// Nil for one never searched
    let row: ImportRow?
    let matches: Matches
    /// Why one never searched wasn't
    var unsearched = RowState.noMatch
    /// A picked file's, every file's row, as only one file adds each song, nil for a playlist's row
    var files: [ImportRow?]?
    /// Opens a search to pick its song by hand, once searching ends
    var choose: (() -> Void)?

    var body: some View {
        let match = matches.song(at: index, row)
        let repeated = match.map { song in files.map { matches.keepers($0)[song.id] != index } ?? false } ?? false
        let song = repeated ? nil : match
        let found: RowState = repeated ? .alreadyAdded : song != nil ? .matched : row.map(state) ?? unsearched
        let shown = song ?? track
        // The file's own name beside the song it matched, to compare them
        let file = files != nil && found == .matched ? track.title : nil
        let label = TrackRowLabel(
            track: shown, number: index + 1, numbered: false, dimmed: song == nil,
            note: found == .matched ? file : found == .searching ? nil : String(localized: found.label)
        )
        .padding(.horizontal, Metrics.pagePadding)
        let tappable = choose != nil && matches.songs != nil
        Group {
            if let choose, tappable {
                Button(action: choose) { label.contentShape(Rectangle()) }
                    .buttonStyle(RowPress())
            } else {
                label.accessibilityElement(children: .ignore)
            }
        }
        .accessibilityLabel([shown.title, shown.artistNames, file ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityValue(Text(plain: found.label))
        .accessibilityHint(tappable ? Text("Searches for this song.") : Text(verbatim: ""))
    }

    private func state(_ row: ImportRow) -> RowState {
        if matches.missed.contains(row) { return .noMatch }
        return matches.failed.contains(row) ? .failed : .searching
    }
}

/// A row by its place, whose song is picked by hand
struct ImportChoice: Identifiable {
    let id: Int
}

/// Opens the song picker for the row being chosen
struct SongPicking: ViewModifier {
    @Binding var choosing: ImportChoice?
    let matches: Matches
    /// Read only on a pick, as in `ImportSheet`
    let rows: () -> [ImportRow?]
    /// The row's song as the import has it
    let track: (Int) -> Track

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content.sheet(item: $choosing) { row in
            SongPickerSheet(file: track(row.id)) { matches.choose($0, at: row.id, in: rows()) }
                .preferredColorScheme(app.theme.colorScheme)
                .cappedTypeSize()
        }
    }
}

enum RowState {
    case matched, noMatch, failed, searching, unplayable, notDownloaded, alreadyAdded

    var label: LocalizedStringResource {
        switch self {
        case .matched: "Matched"
        case .noMatch: "No match"
        case .failed: "Couldn't search"
        case .searching: "Searching"
        case .unplayable: "Can't be played"
        case .notDownloaded: "Couldn't download"
        case .alreadyAdded: "Already added"
        }
    }
}

/// A class, so answers change collections in place
@Observable
final class Matches {
    var found: [ImportRow: Track] = [:]
    /// Picked by hand, by place in the rows, over what was found
    var chosen: [Int: Track] = [:]
    var missed: Set<ImportRow> = []
    var failed: Set<ImportRow> = []
    var matched = 0
    /// Bumped by Retry, which searches only failed rows
    var attempt = 0
    /// Each song once in file order, at its keeping row, set when searching ends and on each hand pick
    var songs: [Track]?

    func search(_ rows: [ImportRow?], api: YTMusic) async {
        let searched = rows.compactMap(\.self)
        let asked = attempt == 0 ? searched : searched.filter(failed.contains)
        if attempt == 0 { matched = searched.count(where: { $0.videoId != nil }) }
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
        settle(rows)
    }

    func song(at index: Int, _ row: ImportRow?) -> Track? {
        chosen[index] ?? row.flatMap { $0.videoId == nil ? found[$0] : $0.track }
    }

    func choose(_ song: Track, at index: Int, in rows: [ImportRow?]) {
        chosen[index] = song
        // Out of Retry and its count once every row sharing it is picked by hand
        if let row = rows[index], !rows.indices.contains(where: { rows[$0] == row && chosen[$0] == nil }) { failed.remove(row) }
        settle(rows)
    }

    /// The row keeping each song, the first picking it by hand, else the first matching it
    func keepers(_ rows: [ImportRow?]) -> [String: Int] {
        var keep: [String: Int] = [:]
        for (index, song) in chosen.sorted(by: { $0.key < $1.key }) where keep[song.id] == nil { keep[song.id] = index }
        for index in rows.indices {
            if let song = song(at: index, rows[index]), keep[song.id] == nil { keep[song.id] = index }
        }
        return keep
    }

    private func settle(_ rows: [ImportRow?]) {
        // YouTube refuses a song already in the playlist
        let keep = keepers(rows)
        songs = rows.indices.compactMap { index in song(at: index, rows[index]).flatMap { keep[$0.id] == index ? $0 : nil } }
    }
}
