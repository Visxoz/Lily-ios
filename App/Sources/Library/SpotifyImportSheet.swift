import SwiftUI
import YTMCore

/// The Spotify library's playlists, the one picked handed to the import sheet as a file's rows are
struct SpotifyImportSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var playlists: [SpotifyPlaylist]?
    /// Its songs read while set
    @State private var chosen: SpotifyPlaylist?

    private static let rowHeight: CGFloat = 48

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .sheetChrome("Import playlist", dismiss: dismiss, theme: theme)
                .toolbar {
                    // Signed in once the library has loaded
                    if let playlists {
                        ToolbarItem(placement: .primaryAction) {
                            if let chosen, !playlists.contains(chosen) {
                                ProgressView()
                                    .tint(theme.textSecondary)
                            } else {
                                // The system's own button pastes without the Allow Paste alert
                                PasteButton(payloadType: String.self) { strings in
                                    Task { @MainActor in paste(strings.first ?? "") }
                                }
                                .labelStyle(.iconOnly)
                                .disabled(chosen != nil)
                            }
                        }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .task { await load() }
        .task(id: chosen) { await read() }
    }

    @ViewBuilder
    private var content: some View {
        if let playlists {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(playlists) { playlist in
                        row(playlist)
                    }
                    if playlists.isEmpty {
                        Text("You have no playlists on Spotify.")
                            .scaledFont(14)
                            .foregroundStyle(theme.textSecondary)
                            .padding(12)
                    }
                }
                .padding(.horizontal, 12)
            }
        } else {
            ProgressView()
                .controlSize(.large)
                .tint(theme.accent)
        }
    }

    private func row(_ playlist: SpotifyPlaylist) -> some View {
        Button { chosen = playlist } label: {
            HStack(spacing: 12) {
                Text(plain: "\(playlist.name)")
                    .scaledFont(14)
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if chosen == playlist {
                    ProgressView()
                        .tint(theme.textSecondary)
                } else if let count = playlist.count {
                    Text("\(count) songs")
                        .scaledFont(13)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
        // One at a time, as each hands over to the import sheet
        .disabled(chosen != nil)
    }

    private func load() async {
        await app.loadOrDismiss(dismiss, failure: { "Couldn't load your playlists: \($0)" }) {
            playlists = try await MotionArtwork.shared.spotifyPlaylists()
        }
    }

    /// A shared playlist read as a listed one is, named for the import sheet to rename
    private func paste(_ link: String) {
        // A row tapped since the paste began keeps its read
        guard chosen == nil else { return }
        guard let linked = SpotifyPlaylist(link: link, name: String(localized: "Spotify playlist")) else {
            return app.showToast("Copy a Spotify playlist link first")
        }
        chosen = linked
    }

    private func read() async {
        guard let chosen else { return }
        do {
            let (rows, cut) = try await MotionArtwork.shared.spotifyRows(of: chosen)
            // Closed as the last page landed
            guard !Task.isCancelled else { return }
            guard !rows.isEmpty else {
                app.showToast("Found no songs in \u{201C}\(chosen.name)\u{201D}")
                self.chosen = nil
                return
            }
            app.sheet = .importPlaylist(PlaylistFile(name: chosen.name, rows: rows, cut: cut))
        } catch let error where !Task.isCancelled {
            app.showToast("\(sentence(for: error))")
            self.chosen = nil
        } catch {
            // Closed while reading
        }
    }
}
