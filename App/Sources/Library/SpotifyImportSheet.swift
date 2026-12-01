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
                .background(theme.menu)
                .navigationTitle("Import playlist")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .close) { dismiss() }
                            .tint(theme.text)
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
        do {
            playlists = try await MotionArtwork.shared.spotifyPlaylists()
        } catch let error where !Task.isCancelled {
            app.showToast("Couldn't load your playlists: \(sentence(for: error))")
            dismiss()
        } catch {
            // Closed while loading
        }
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
