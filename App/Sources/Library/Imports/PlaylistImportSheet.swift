import Observation
import SwiftUI
import YTMCore

/// Finds a file's songs while open, so closing makes no playlist
struct PlaylistImportSheet: View {
    let file: PlaylistFile

    @Environment(AppModel.self) private var app
    @State private var name: PlaylistName
    @State private var matches = Matches()

    init(file: PlaylistFile) {
        self.file = file
        _name = State(initialValue: PlaylistName(file.name))
    }

    var body: some View {
        ImportSheet(
            title: "Import playlist", confirm: "Create", ready: !name.isEmpty, matches: matches,
            rows: { file.rows }, track: { file.rows[$0].track }, action: create
        ) { choose in
            PlaylistNameField(name: name)
            ImportStatus(cut: file.cut, count: file.rows.count, matches: matches)
            ImportMatchRows(rows: file.rows, matches: matches, choose: choose)
        }
    }

    private func create() {
        guard let songs = matches.songs else { return }
        let title = name.trimmed
        app.savePlaylist { [player = app.player, title] in await player.savePlaylist(title, songs: songs) }
    }
}

/// Keeps typing in the name field from redrawing the whole import sheet
@Observable
private final class PlaylistName {
    var text: String {
        didSet {
            let empty = trimmed.isEmpty
            if isEmpty != empty { isEmpty = empty }
        }
    }

    private(set) var isEmpty: Bool

    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(_ text: String) {
        self.text = text
        isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private struct PlaylistNameField: View {
    @Bindable var name: PlaylistName
    @Environment(\.theme) private var theme

    var body: some View {
        TextField("Name", text: $name.text)
            .scaledFont(16, weight: .semibold)
            .foregroundStyle(theme.text)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: Theme.panelRadius).fill(theme.elevated))
            .padding(.horizontal, Metrics.pagePadding)
    }
}
