import SwiftUI
import YTMCore

/// Library's own pages, reachable offline
struct LibraryShortcuts: ToolbarContent {
    @Environment(AppModel.self) private var app

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarLeading) {
            shortcut(.downloaded, "Downloads", .downloads)
            shortcut(.folder, "Your files", .yourFiles)
            if app.isSignedIn {
                Menu {
                    Button("Uploads") { app.open(.libraryUploads) }
                    Button("Uploaded albums") { app.open(.libraryUploadedAlbums) }
                    Button("Uploaded artists") { app.open(.libraryUploadedArtists) }
                } label: {
                    label(.upload, "Uploads")
                }
            }
            shortcut(.chart, "Replay", .replay)
            shortcut(.radar, "Release Radar", .releaseRadar)
        }
    }

    private func shortcut(_ icon: Icon, _ title: LocalizedStringResource, _ route: Route) -> some View {
        Button { app.open(route) } label: { label(icon, title) }
    }

    /// Toolbars show the icon alone, the title still reads out and fills the large content viewer
    private func label(_ icon: Icon, _ title: LocalizedStringResource) -> some View {
        Label { Text(plain: title) } icon: { Image(icon: icon) }
    }
}
