import SwiftUI
import YTMCore
import YTMPlayback

/// Finds the files' songs while open, so closing adds none
struct FileImportSheet: View {
    let picked: PickedFiles
    private let rows: [ImportRow?]
    private let searchableCount: Int

    @Environment(AppModel.self) private var app
    @State private var matches = Matches()

    init(picked: PickedFiles) {
        self.picked = picked
        let rows = picked.songs.map(\.row)
        self.rows = rows
        searchableCount = rows.count { $0 != nil }
    }

    var body: some View {
        ImportSheet(title: "Add files", confirm: "Add", matches: matches, rows: { rows }, track: { picked.songs[$0].track }, action: add) { choose in
            ImportStatus(cut: false, count: searchableCount, matches: matches)
            ForEach(picked.songs.indices, id: \.self) { index in
                let song = picked.songs[index]
                // Without a length it can't be played or matched
                let playable = song.fetched && song.tags?.seconds != nil
                MatchRow(
                    index: index, track: song.track, row: song.row, matches: matches,
                    unsearched: !song.fetched ? .notDownloaded : !playable ? .unplayable : song.held ? .alreadyAdded : .noMatch,
                    deduplicate: true,
                    choose: playable && !song.held ? { choose(index) } : nil
                )
            }
        }
    }

    /// Each song once, from the file keeping it
    private func add() {
        let keep = matches.keepers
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
