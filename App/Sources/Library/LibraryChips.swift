import SwiftUI
import YTMCore

/// Library's own pages by name, all but liked music and uploads reachable offline and signed out
struct LibraryChips: View {
    static let topPadding: CGFloat = 8

    @Environment(AppModel.self) private var app

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                // Library's playlists leave it out
                if app.isSignedIn { chip(.thumbUpFilled, "Liked music", .likedSongs) }
                chip(.downloaded, "Downloads", .downloads)
                chip(.chart, "Replay", .replay)
                chip(.radar, "Release Radar", .releaseRadar)
                chip(.folder, "Your files", .yourFiles)
                if app.isSignedIn {
                    Menu {
                        Button("Uploads") { app.open(.libraryUploads) }
                        Button("Uploaded albums") { app.open(.libraryUploadedAlbums) }
                        Button("Uploaded artists") { app.open(.libraryUploadedArtists) }
                    } label: {
                        ChipLabel(title: "Uploads", icon: .upload)
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, Metrics.pagePadding, for: .scrollContent)
        .scrollClipDisabled()
        .padding(.top, Self.topPadding)
    }

    private func chip(_ icon: Icon, _ title: LocalizedStringResource, _ route: Route) -> some View {
        Pill(title: title, icon: icon, active: false) { app.open(route) }
    }
}
