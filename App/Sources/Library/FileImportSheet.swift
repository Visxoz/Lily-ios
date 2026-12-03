import SwiftUI
import YTMCore
import YTMPlayback

/// Finds the files' songs while open, so closing adds none
struct FileImportSheet: View {
    let picked: PickedFiles

    @Environment(AppModel.self) private var app
    @State private var matches = Matches()

    var body: some View {
        ImportSheet(title: "Add files", confirm: "Add", matches: matches, rows: picked.songs.compactMap(\.row), action: add) {
            ImportStatus(cut: false, count: picked.songs.count { $0.row != nil }, matches: matches)
            ForEach(picked.songs.indices, id: \.self) { index in
                let song = picked.songs[index]
                MatchRow(
                    index: index, track: song.track, row: song.row, matches: matches,
                    // Without a length it can't be played or matched
                    unsearched: !song.fetched ? .notDownloaded : song.tags?.seconds == nil ? .unplayable : song.held ? .alreadyAdded : .noMatch,
                    earlier: picked.songs[..<index]
                )
            }
        }
    }

    /// Each song once, its first file in the pick
    private func add() {
        var seen = Set<String>()
        let files = picked.songs.compactMap { song -> PickedFLAC? in
            guard let row = song.row, let tags = song.tags, let match = matches.found[row], seen.insert(match.id).inserted else { return nil }
            return PickedFLAC(url: song.url, tags: tags, song: match)
        }
        Task { [yours = app.player.files, access = picked.access] in
            await yours.add(files)
            // The scopes outlast the sheet until the copies end
            withExtendedLifetime(access) {}
        }
    }
}
