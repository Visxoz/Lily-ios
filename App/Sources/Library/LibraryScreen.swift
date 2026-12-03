import SwiftUI
import YTMCore

struct LibraryScreen: View {
    @Environment(AppModel.self) private var app
    @State private var importing = false

    var body: some View {
        Group {
            if app.isSignedIn {
                PageScreen(route: .library)
            } else {
                BringYourLibrary()
            }
        }
        // In the toolbar, so downloads stay reachable offline when the library page can't load.
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { app.open(.downloads) } label: { Image(icon: .downloaded) }
                    .accessibilityLabel("Downloads")
            }
            // One menu, so the title keeps its room
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Release Radar") { app.open(.releaseRadar) }
                    Button("Replay") { app.open(.replay) }
                    Button("Your files") { app.open(.yourFiles) }
                    if app.isSignedIn {
                        Button("Uploads") { app.open(.libraryUploads) }
                        Button("Uploaded albums") { app.open(.libraryUploadedAlbums) }
                        Button("Uploaded artists") { app.open(.libraryUploadedArtists) }
                    }
                    Button("Import playlist") { importing = true }
                } label: {
                    Image(icon: .more)
                }
                .accessibilityLabel("More options")
                // On the button, so the choice points at it
                .modifier(PlaylistImportAction(asked: $importing))
            }
        }
    }
}

private struct BringYourLibrary: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Bring your library")
                    .scaledFont(16, weight: .bold)
                    .foregroundStyle(theme.text)
                Text("Sign in to see your playlists, albums and listening history here.")
                    .scaledFont(13)
                    .foregroundStyle(theme.textSecondary)
                PillButton(title: "Sign in", primary: true, small: true) { app.sheet = .signIn }
                    .padding(.top, 6)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Theme.panelRadius).fill(theme.elevated))
            .padding(Metrics.pagePadding)
        }
        .tracksScroll()
        .background(alignment: .top) {
            PageTint(colour: Theme.routeTint(.library), top: 0)
                .ignoresSafeArea(edges: .top)
        }
        .background(theme.panel)
    }
}
