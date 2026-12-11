import SwiftUI
import YTMCore

/// A playlist made signed out, built on the phone
struct LocalPlaylistScreen: View {
    let id: UUID

    @Environment(AppModel.self) private var app
    @State private var renaming = false
    @State private var deleting = false
    @State private var name = ""
    /// Deleted here, so the page leaving shows nothing rather than a missing playlist
    @State private var deleted = false

    var body: some View {
        if let playlist = app.locals.library.playlist(id) {
            content(playlist)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) { menu(playlist) }
                }
                .alert("Rename playlist", isPresented: $renaming) {
                    TextField("Title", text: $name)
                        .onSubmit(rename)
                    Button("Cancel", role: .cancel) {}
                    Button("Save", action: rename)
                }
                .alert("Delete playlist", isPresented: $deleting) {
                    Button("Cancel", role: .cancel) {}
                    Button("Delete", role: .destructive) {
                        deleted = true
                        app.deleteLocal(playlist)
                    }
                } message: {
                    Text("Delete \u{201C}\(playlist.title)\u{201D} from this phone? This can't be undone.")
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
            PageContent(page: Page(header: header, sections: [.tracks(TrackSection(title: "", tracks: playlist.tracks, mode: .section))]), route: route)
                .environment(\.localPlaylist, id)
        }
    }

    private func menu(_ playlist: LocalPlaylist) -> some View {
        Menu {
            Button("Rename") {
                name = playlist.title
                renaming = true
            }
            // A copy, this one stays on the phone
            if app.isSignedIn, !playlist.tracks.isEmpty {
                Button("Save to YouTube") {
                    app.savePlaylist { [player = app.player] in await player.savePlaylist(playlist.title, songs: playlist.tracks) }
                }
            }
            if !playlist.tracks.isEmpty {
                PlaylistExportItems(title: playlist.title) { [tracks = playlist.tracks] in tracks }
            }
            Button("Delete playlist", role: .destructive) { deleting = true }
        } label: {
            Image(icon: .more)
        }
        .accessibilityLabel("More")
    }

    private func rename() {
        app.renameLocal(id, to: name)
    }
}

/// Signed out Library's playlists and saved albums, its own view so an edit redraws these rows alone
struct LocalLibraryRows: View {
    /// While Library is searched, what was found in its playlists, saved albums and saved playlists by index
    var found: [[Int]]?

    @Environment(AppModel.self) private var app

    var body: some View {
        let library = app.locals.library
        let playlists = found.map { $0[0].map { library.playlists[$0] } } ?? library.playlists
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
                if let albums = YTMCore.Section.cards(String(localized: "Albums"), library.saves(of: .album), layout: .carousel), found?[1].isEmpty != true {
                    SectionRows(section: albums, width: 0, rows: found?[1])
                }
                if let saved = YTMCore.Section.cards(String(localized: "Saved playlists"), library.saves(of: .playlist), layout: .carousel), found?[2].isEmpty != true {
                    SectionRows(section: saved, width: 0, rows: found?[2])
                }
            }
        }
        // Again should the file have been locked at launch
        .task { await app.locals.load() }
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
