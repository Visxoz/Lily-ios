import SwiftUI
import YTMCore

/// Finds a file's songs while open, so closing makes no playlist
struct PlaylistImportSheet: View {
    let file: PlaylistFile

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @State private var name: String
    @State private var matches = Matches()
    @State private var choosing: ImportChoice?

    init(file: PlaylistFile) {
        self.file = file
        _name = State(initialValue: file.name)
    }

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ImportSheet(title: "Import playlist", confirm: "Create", ready: !title.isEmpty, matches: matches, rows: { file.rows }, action: create) {
            TextField("Name", text: $name)
                .scaledFont(16, weight: .semibold)
                .foregroundStyle(theme.text)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: Theme.panelRadius).fill(theme.elevated))
                .padding(.horizontal, Metrics.pagePadding)
            ImportStatus(cut: file.cut, count: file.rows.count, matches: matches)
            ForEach(file.rows.indices, id: \.self) { index in
                MatchRow(
                    index: index, track: file.rows[index].track, row: file.rows[index], matches: matches,
                    choose: { choosing = ImportChoice(id: index) }
                )
            }
        }
        .modifier(SongPicking(choosing: $choosing, matches: matches, rows: { file.rows }, track: { file.rows[$0].track }))
    }

    private func create() {
        guard let songs = matches.songs else { return }
        app.savePlaylist { [player = app.player, title] in await player.savePlaylist(title, songs: songs) }
    }
}
