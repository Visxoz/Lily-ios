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
    let rows: [ImportRow]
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
            .background(theme.menu)
            .navigationTitle(Text(title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                        .tint(theme.text)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirm) {
                        dismiss()
                        action()
                    }
                    .disabled(matches.songs?.isEmpty != false || !ready)
                }
            }
        }
        // A stray swipe would lose a long search, the close button still works
        .interactiveDismissDisabled(matches.songs == nil)
        .task(id: matches.attempt) { await matches.search(rows, api: app.api) }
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
    /// A picked file's, those before it, whose songs it can't add again, nil for a playlist's row
    var earlier: ArraySlice<PickedSong>?

    var body: some View {
        let match = row.flatMap { $0.videoId == nil ? matches.found[$0] : $0.track }
        let repeated = match.map { song in earlier?.contains { picked in picked.row.flatMap { matches.found[$0] }?.id == song.id } == true } ?? false
        let song = repeated ? nil : match
        let found: RowState = repeated ? .alreadyAdded : row.map { state($0, matched: song != nil) } ?? unsearched
        let shown = song ?? track
        // The file's own name beside the song it matched, to compare them
        let file = earlier != nil && found == .matched ? track.title : nil
        TrackRowLabel(
            track: shown, number: index + 1, numbered: false, dimmed: song == nil,
            note: found == .matched ? file : found == .searching ? nil : String(localized: found.label)
        )
        .padding(.horizontal, Metrics.pagePadding)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([shown.title, shown.artistNames, file ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityValue(Text(plain: found.label))
    }

    private func state(_ row: ImportRow, matched: Bool) -> RowState {
        if matched { return .matched }
        if matches.missed.contains(row) { return .noMatch }
        return matches.failed.contains(row) ? .failed : .searching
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
