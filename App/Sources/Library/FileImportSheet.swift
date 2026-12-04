import SwiftUI
import YTMAudio
import YTMCore
import YTMPlayback

/// Finds the files' songs while open, so closing adds none
struct FileImportSheet: View {
    let picked: PickedFiles

    @Environment(AppModel.self) private var app
    @State private var matches = Matches()
    /// The file whose song is picked by hand
    @State private var choosing: Choosing?

    private var rows: [ImportRow?] { picked.songs.map(\.row) }

    var body: some View {
        let rows = self.rows
        ImportSheet(title: "Add files", confirm: "Add", matches: matches, rows: { rows }, action: add) {
            ImportStatus(cut: false, count: picked.songs.count { $0.row != nil }, matches: matches)
            ForEach(picked.songs.indices, id: \.self) { index in
                let song = picked.songs[index]
                // Without a length it can't be played or matched
                let playable = song.fetched && song.tags?.seconds != nil
                MatchRow(
                    index: index, track: song.track, row: song.row, matches: matches,
                    unsearched: !song.fetched ? .notDownloaded : song.read == .failure(.appleLossless) ? .appleLossless
                        : !playable ? .unplayable : song.held ? .alreadyAdded : .noMatch,
                    files: rows,
                    choose: playable && !song.held ? { choosing = Choosing(id: index) } : nil
                )
            }
        }
        .sheet(item: $choosing) { file in
            SongPickerSheet(file: picked.songs[file.id].track) { matches.choose($0, at: file.id, in: rows) }
                .preferredColorScheme(app.theme.colorScheme)
                .cappedTypeSize()
        }
    }

    /// A file by its place in the pick
    private struct Choosing: Identifiable {
        let id: Int
    }

    /// Each song once, from the file keeping it
    private func add() {
        let keep = matches.keepers(rows)
        let files = picked.songs.indices.compactMap { index -> PickedAudio? in
            let song = picked.songs[index]
            guard let tags = song.tags, let match = matches.song(at: index, song.row), keep[match.id] == index else { return nil }
            return PickedAudio(url: song.url, tags: tags, song: match)
        }
        Task { [yours = app.player.files, access = picked.access] in
            await yours.add(files)
            // The scopes outlast the sheet until the copies end
            withExtendedLifetime(access) {}
        }
    }
}
