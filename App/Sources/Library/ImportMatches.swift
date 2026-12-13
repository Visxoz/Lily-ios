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
    /// The row's song as the import has it
    let track: (Int) -> Track
    let action: () -> Void
    @ViewBuilder let content: (@escaping (Int) -> Void) -> Content

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var choosing: ImportChoice?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    content { choosing = ImportChoice(id: $0) }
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
        .interactiveDismissDisabled(matches.songs == nil || matches.hasChosen)
        .sheet(item: $choosing) { row in
            SongPickerSheet(track: track(row.id)) { matches.choose($0, at: row.id) }
                .preferredColorScheme(app.theme.colorScheme)
                .cappedTypeSize()
        }
        .task(id: matches.attempt) { await matches.search(rows(), api: app.api) }
    }
}

/// Shared list of searchable import rows for playlist and history imports
struct ImportMatchRows: View {
    let rows: [ImportRow]
    let matches: Matches
    let choose: (Int) -> Void

    var body: some View {
        ForEach(rows.indices, id: \.self) { index in
            MatchRow(
                index: index, track: rows[index].track, row: rows[index], matches: matches,
                choose: { choose(index) }
            )
        }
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
                if matches.failedCount > 0 {
                    Text("Couldn't search for \(matches.failedCount) songs. YouTube may be busy or you may be offline.")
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
    /// True for picked files, where only one file keeps each matched song
    var deduplicate = false
    /// Opens a search to pick its song by hand, once searching ends
    var choose: (() -> Void)?

    @State private var slot: MatchRowSlot

    init(
        index: Int,
        track: Track,
        row: ImportRow?,
        matches: Matches,
        unsearched: RowState = .noMatch,
        deduplicate: Bool = false,
        choose: (() -> Void)? = nil
    ) {
        self.index = index
        self.track = track
        self.row = row
        self.matches = matches
        self.unsearched = unsearched
        self.deduplicate = deduplicate
        self.choose = choose
        let initial = matches.initialState(at: index, row: row, unsearched: unsearched, deduplicate: deduplicate)
        _slot = State(initialValue: MatchRowSlot(song: initial.song, state: initial.state, unsearched: unsearched, deduplicate: deduplicate))
    }

    var body: some View {
        let song = slot.song
        let found = slot.state
        let shown = song ?? track
        // The file's own name beside the song it matched, to compare them
        let file = deduplicate && found == .matched ? track.title : nil
        let label = TrackRowLabel(
            track: shown, number: index + 1, numbered: false, dimmed: song == nil,
            note: found == .matched ? file : found == .searching ? nil : String(localized: found.label)
        )
        .padding(.horizontal, Metrics.pagePadding)
        let tappable = choose != nil && matches.isSettled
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
        .onAppear { matches.attach(slot, at: index, row: row) }
        .onDisappear { matches.detach(slot, at: index) }
    }
}

/// A row by its place, whose song is picked by hand
private struct ImportChoice: Identifiable {
    let id: Int
}

enum RowState: Equatable {
    case matched
    case noMatch
    case failed
    case searching
    case unplayable
    case notDownloaded
    case alreadyAdded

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

/// Per-visible-row state, so an incoming match only redraws its own visible rows
@Observable
final class MatchRowSlot {
    var song: Track?
    var state: RowState
    @ObservationIgnored let unsearched: RowState
    @ObservationIgnored let deduplicate: Bool

    init(song: Track?, state: RowState, unsearched: RowState, deduplicate: Bool) {
        self.song = song
        self.state = state
        self.unsearched = unsearched
        self.deduplicate = deduplicate
    }
}

/// A class, so answers change collections in place without redrawing off-screen rows
@Observable
final class Matches {
    private(set) var matched = 0
    private(set) var failedCount = 0
    private(set) var hasChosen = false
    /// Flips only when searching starts or finishes, so MatchRow never tracks `songs` directly
    private(set) var isSettled = false
    /// Bumped by Retry, which searches only failed rows
    var attempt = 0
    /// Each song once in file order, at its keeping row, set when searching ends and on each hand pick
    private(set) var songs: [Track]?

    @ObservationIgnored private var rows: [ImportRow?] = []
    @ObservationIgnored private var indicesByRow: [ImportRow: [Int]] = [:]
    @ObservationIgnored private var found: [ImportRow: Track] = [:]
    /// Picked by hand, by place in the rows, over what was found
    @ObservationIgnored private var chosen: [Int: Track] = [:]
    @ObservationIgnored private var missed: Set<ImportRow> = []
    @ObservationIgnored private var failed: Set<ImportRow> = []
    /// The row keeping each song, the first picking it by hand, else the first matching it
    @ObservationIgnored private(set) var keepers: [String: Int] = [:]
    @ObservationIgnored private var slots: [Int: MatchRowSlot] = [:]

    func search(_ incoming: [ImportRow?], api: YTMusic) async {
        if attempt == 0 {
            rows = incoming
            var byRow: [ImportRow: [Int]] = [:]
            byRow.reserveCapacity(incoming.count)
            keepers.removeAll(keepingCapacity: true)
            var preMatched = 0
            for (index, row) in incoming.enumerated() {
                guard let row else { continue }
                byRow[row, default: []].append(index)
                if row.videoId != nil {
                    preMatched += 1
                    let track = row.track
                    if keepers[track.id] == nil { keepers[track.id] = index }
                }
            }
            indicesByRow = byRow
            matched = preMatched
        }
        let searched = rows.compactMap(\.self)
        let retried = failed
        let asked = attempt == 0 ? searched : searched.filter(retried.contains)
        failed = []
        failedCount = 0
        songs = nil
        isSettled = false
        if attempt == 0 {
            refreshVisibleSlots()
        } else {
            for row in retried { refreshSlots(for: row) }
        }
        let copies = Dictionary(asked.lazy.map { ($0, 1) }, uniquingKeysWith: +)
        await api.findSongs(for: asked) { @MainActor [self] answered, match in
            switch match {
            case .song(let track):
                for row in answered {
                    found[row] = track
                    matched += copies[row] ?? 1
                    // Hand-picked rows keep their own choice, so only an unpicked row can take over as keeper
                    if let first = indicesByRow[row]?.first(where: { chosen[$0] == nil }) {
                        updateKeeper(for: track, candidate: first)
                    }
                    refreshSlots(for: row)
                }
            case .none:
                missed.formUnion(answered)
                for row in answered { refreshSlots(for: row) }
            case .failed:
                failed.formUnion(answered)
                failedCount = failed.count
                for row in answered { refreshSlots(for: row) }
            }
        }
        guard !Task.isCancelled else { return }
        settle()
    }

    func song(at index: Int, _ row: ImportRow?) -> Track? {
        chosen[index] ?? row.flatMap { $0.videoId == nil ? found[$0] : $0.track }
    }

    func choose(_ song: Track, at index: Int) {
        chosen[index] = song
        if !hasChosen { hasChosen = true }
        // Out of Retry and its count once every row sharing it is picked by hand
        if rows.indices.contains(index), let row = rows[index],
           !(indicesByRow[row] ?? []).contains(where: { chosen[$0] == nil })
        {
            failed.remove(row)
            failedCount = failed.count
        }
        settle()
    }

    func initialState(at index: Int, row: ImportRow?, unsearched: RowState, deduplicate: Bool) -> (song: Track?, state: RowState) {
        resolve(at: index, row: row, unsearched: unsearched, deduplicate: deduplicate)
    }

    func attach(_ slot: MatchRowSlot, at index: Int, row: ImportRow?) {
        slots[index] = slot
        refresh(slot, at: index, row: row)
    }

    func detach(_ slot: MatchRowSlot, at index: Int) {
        if slots[index] === slot { slots[index] = nil }
    }

    private func updateKeeper(for track: Track, candidate: Int) {
        if let existing = keepers[track.id] {
            // A hand-picked row keeps priority over any auto-matched row
            guard chosen[existing]?.id != track.id, candidate < existing else { return }
            keepers[track.id] = candidate
            if let displaced = slots[existing] { refresh(displaced, at: existing) }
        } else {
            keepers[track.id] = candidate
        }
    }

    private func rebuildKeepers() {
        var keep: [String: Int] = [:]
        keep.reserveCapacity(keepers.count + 1)
        for (index, song) in chosen.sorted(by: { $0.key < $1.key }) where keep[song.id] == nil { keep[song.id] = index }
        for index in rows.indices {
            if let song = song(at: index, rows[index]), keep[song.id] == nil { keep[song.id] = index }
        }
        keepers = keep
    }

    private func refreshSlots(for row: ImportRow) {
        guard !slots.isEmpty, let indices = indicesByRow[row] else { return }
        for index in indices {
            if let slot = slots[index] { refresh(slot, at: index) }
        }
    }

    private func refreshVisibleSlots() {
        for (index, slot) in slots { refresh(slot, at: index) }
    }

    private func refresh(_ slot: MatchRowSlot, at index: Int, row explicitRow: ImportRow? = nil) {
        let row = rows.indices.contains(index) ? rows[index] : explicitRow
        let resolved = resolve(at: index, row: row, unsearched: slot.unsearched, deduplicate: slot.deduplicate)
        if slot.song != resolved.song { slot.song = resolved.song }
        if slot.state != resolved.state { slot.state = resolved.state }
    }

    private func resolve(at index: Int, row: ImportRow?, unsearched: RowState, deduplicate: Bool) -> (song: Track?, state: RowState) {
        let match = song(at: index, row)
        // Keepers are seeded once search begins, so pre-matched rows never flash already added on frame 1
        let repeated = deduplicate && !rows.isEmpty && match.map { keepers[$0.id] != index } == true
        let shown = repeated ? nil : match
        let state: RowState = if repeated {
            .alreadyAdded
        } else if shown != nil {
            .matched
        } else if let row {
            if missed.contains(row) {
                .noMatch
            } else if failed.contains(row) {
                .failed
            } else {
                .searching
            }
        } else {
            unsearched
        }
        return (shown, state)
    }

    private func settle() {
        rebuildKeepers()
        // YouTube refuses a song already in the playlist
        songs = rows.indices.compactMap { index in song(at: index, rows[index]).flatMap { keepers[$0.id] == index ? $0 : nil } }
        isSettled = true
        refreshVisibleSlots()
    }
}
