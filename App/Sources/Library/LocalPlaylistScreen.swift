import SwiftUI
import YTMCore

/// A playlist made signed out, built on the phone
struct LocalPlaylistScreen: View {
    let id: UUID

    @Environment(AppModel.self) private var app
    /// Deleted here, so the page leaving shows nothing rather than a missing playlist
    @State private var deleted = false

    var body: some View {
        if let playlist = app.locals.library.playlist(id) {
            content(playlist)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        RenameDeleteMenu(
                            currentName: playlist.title,
                            renameTitle: "Rename playlist",
                            field: "Title",
                            deleteTitle: "Delete playlist",
                            deleteMessage: "Delete \u{201C}\(playlist.title)\u{201D} from this phone? This can't be undone.",
                            onRename: { app.renameLocal(id, to: $0) },
                            onDelete: {
                                deleted = true
                                app.deleteLocal(playlist)
                            }
                        ) {
                            EmptyView()
                        } after: {
                            // A copy, this one stays on the phone
                            if app.isSignedIn, !playlist.tracks.isEmpty {
                                Button("Save to YouTube") {
                                    app.savePlaylist { [player = app.player] in await player.savePlaylist(playlist.title, songs: playlist.tracks) }
                                }
                            }
                            if !playlist.tracks.isEmpty {
                                PlaylistExportItems(title: playlist.title) { [tracks = playlist.tracks] in tracks }
                            }
                        }
                    }
                }
        } else if !deleted {
            PageStatus(phase: .empty("This playlist isn't on this phone."), tint: Theme.routeTint(.localPlaylist(id)))
        }
    }

    @ViewBuilder
    private func content(_ playlist: LocalPlaylist) -> some View {
        let route = Route.localPlaylist(id)
        if playlist.tracks.isEmpty {
            PageStatus(phase: .empty("Add songs with Save to playlist in any song's menu."), tint: Theme.routeTint(route))
                .navigationTitle(playlist.title)
        } else {
            let header = PageHeader(
                label: String(localized: "Playlist"), title: playlist.title, subtitle: String(localized: "On this phone"),
                meta: Formatting.songs(playlist.tracks.count)
            )
            LocalSortedPage(
                page: Page(header: header, sections: [.tracks(TrackSection(title: "", tracks: playlist.tracks, mode: .section))]),
                route: route
            )
            .environment(\.localPlaylist, id)
        }
    }
}

/// Signed out Library's playlists and saved albums, its own view so an edit redraws these rows alone
struct LocalLibraryRows: View {
    /// While Library is searched, what was found in its playlists, saved albums and saved playlists by index
    var found: [[Int]]?

    @Environment(AppModel.self) private var app

    var body: some View {
        let library = app.locals.library
        let playlists = found.flatMap(\.first).map { $0.compactMap { library.playlists.indices.contains($0) ? library.playlists[$0] : nil } } ?? library.playlists
        VStack(alignment: .leading, spacing: 0) {
            if !playlists.isEmpty {
                SectionHeader(title: String(localized: "Playlists on this phone"), more: nil)
                Carousel {
                    ForEach(playlists) { playlist in
                        IconTile(icon: .queue, title: playlist.title, subtitle: Formatting.songs(playlist.tracks.count)) {
                            app.open(.localPlaylist(playlist.id))
                        }
                    }
                }
            }
            // Signed in, YouTube's library holds saves and these could not be taken out
            if !app.isSignedIn {
                let albumRows = found.flatMap { $0.count > 1 ? $0[1] : nil }
                let savedRows = found.flatMap { $0.count > 2 ? $0[2] : nil }
                let showAlbums = albumRows?.isEmpty != true
                let showSaved = savedRows?.isEmpty != true
                if showAlbums || showSaved {
                    let (albums, saved) = Self.partition(library.saved, albums: showAlbums, playlists: showSaved)
                    if let section = YTMCore.Section.cards(String(localized: "Albums"), albums, layout: .carousel) {
                        SectionRows(section: section, width: 0, rows: albumRows)
                    }
                    if let section = YTMCore.Section.cards(String(localized: "Saved playlists"), saved, layout: .carousel) {
                        SectionRows(section: section, width: 0, rows: savedRows)
                    }
                }
            }
        }
        // Again should the file have been locked at launch
        .task { await app.locals.load() }
    }

    private static func partition(_ cards: [Card], albums wantAlbums: Bool, playlists wantPlaylists: Bool) -> (albums: [Card], playlists: [Card]) {
        var albums: [Card] = []
        var playlists: [Card] = []
        for card in cards {
            if card.kind == .album, wantAlbums {
                albums.append(card)
            } else if card.kind == .playlist, wantPlaylists {
                playlists.append(card)
            }
        }
        return (albums, playlists)
    }
}

extension LocalLibrary {
    /// Its saved albums or playlists, as Library lists and searches them
    func saves(of kind: CardKind) -> [Card] {
        saved.filter { $0.kind == kind }
    }
}

extension EnvironmentValues {
    /// The phone's own playlist the rows are in, so a song can be taken out
    @Entry var localPlaylist: UUID?
}
