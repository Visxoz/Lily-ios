import SwiftUI

/// Library's own pages, reachable offline
struct LibraryShortcuts: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        // Scrolls where labels run long
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 6) {
                Shortcut(icon: .downloaded, title: "Downloads") { app.open(.downloads) }
                Shortcut(icon: .folder, title: "Your files") { app.open(.yourFiles) }
                if app.isSignedIn {
                    Menu {
                        Button("Uploads") { app.open(.libraryUploads) }
                        Button("Uploaded albums") { app.open(.libraryUploadedAlbums) }
                        Button("Uploaded artists") { app.open(.libraryUploadedArtists) }
                    } label: {
                        ShortcutLabel(icon: .upload, title: "Uploads")
                    }
                }
                Shortcut(icon: .chart, title: "Replay") { app.open(.replay) }
                Shortcut(icon: .radar, title: "Release Radar") { app.open(.releaseRadar) }
            }
            .padding(.horizontal, Metrics.pagePadding)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .padding(.vertical, 8)
    }
}

private struct Shortcut: View {
    let icon: Icon
    let title: LocalizedStringResource
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ShortcutLabel(icon: icon, title: title)
        }
        .buttonStyle(PressScale(scale: 0.94))
    }
}

private struct ShortcutLabel: View {
    let icon: Icon
    let title: LocalizedStringResource

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 7) {
            Circle()
                .fill(theme.hover)
                .frame(width: 54, height: 54)
                .overlay { IconView(icon: icon, size: 26, colour: theme.accent) }
            Text(plain: title)
                .scaledFont(12, weight: .medium)
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .fixedSize()
        }
        .frame(minWidth: 62)
        .contentShape(Rectangle())
    }
}
