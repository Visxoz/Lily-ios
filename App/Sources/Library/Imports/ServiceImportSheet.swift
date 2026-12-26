import SwiftUI
import YTMCore

/// The Spotify library's playlists or a pasted link's, the one picked handed to the import sheet as a file's rows are
struct ServiceImportSheet: View {
    private enum Selection: Equatable {
        case listed(SpotifyPlaylist)
        case spotifyLink(SpotifyPlaylist)
        case appleMusicLink(AppleMusicPlaylist)

        var isPasted: Bool {
            if case .listed = self { false } else { true }
        }

        func read() async throws -> PlaylistFile {
            switch self {
            case .listed(let playlist), .spotifyLink(let playlist):
                let (rows, cut) = try await MotionArtwork.shared.spotifyRows(of: playlist)
                return PlaylistFile(name: playlist.name, rows: rows, cut: cut)
            case .appleMusicLink(let playlist):
                let (name, rows, cut) = try await MotionArtwork.shared.appleMusicRows(of: playlist)
                return PlaylistFile(name: name, rows: rows, cut: cut)
            }
        }
    }

    /// Lists the Spotify library, else only takes a link
    let spotify: Bool

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var playlists: [SpotifyPlaylist]?
    /// Its songs read while set
    @State private var chosen: Selection?

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .sheetChrome("Import playlist", dismiss: dismiss, theme: theme)
                .toolbar {
                    // Signed in once the library has loaded
                    if playlists != nil {
                        ToolbarItem(placement: .primaryAction) {
                            pasteButton
                                .labelStyle(.iconOnly)
                        }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .task { if spotify { await load() } }
        .task(id: chosen) { await read() }
    }

    @ViewBuilder
    private var content: some View {
        if let playlists {
            PickerList {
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
        } else if spotify {
            ProgressView()
                .controlSize(.large)
                .tint(theme.accent)
        } else {
            VStack(spacing: 16) {
                Text("Copy the link of a public Apple Music playlist, then paste it here.")
                    .scaledFont(14)
                    .foregroundStyle(theme.textSecondary)
                    .multilineTextAlignment(.center)
                pasteButton
                    .tint(theme.accent)
            }
            .padding(24)
        }
    }

    @ViewBuilder
    private var pasteButton: some View {
        if chosen?.isPasted == true {
            ProgressView()
                .tint(theme.textSecondary)
        } else {
            // The system's own button pastes without the Allow Paste alert
            PasteButton(payloadType: String.self) { strings in
                Task { @MainActor in paste(strings.first ?? "") }
            }
            .disabled(chosen != nil)
        }
    }

    private func row(_ playlist: SpotifyPlaylist) -> some View {
        Button { chosen = .listed(playlist) } label: {
            HStack(spacing: 12) {
                Text(plain: "\(playlist.name)")
                    .scaledFont(14)
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if chosen == .listed(playlist) {
                    ProgressView()
                        .tint(theme.textSecondary)
                } else if let count = playlist.count {
                    Text("\(count) songs")
                        .scaledFont(13)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: PickerRow.height)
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

    /// A shared playlist read as a listed one is, Spotify's named for the import sheet to rename
    private func paste(_ link: String) {
        // A row tapped since the paste began keeps its read
        guard chosen == nil else { return }
        if let linked = AppleMusicPlaylist(link: link) {
            chosen = .appleMusicLink(linked)
        } else if let linked = SpotifyPlaylist(link: link, name: String(localized: "Spotify playlist")) {
            chosen = .spotifyLink(linked)
        } else {
            app.showToast("Copy an Apple Music or Spotify playlist link first")
        }
    }

    private func read() async {
        guard let chosen else { return }
        do {
            let file = try await chosen.read()
            // Closed as the last page landed
            guard !Task.isCancelled else { return }
            guard !file.rows.isEmpty else {
                app.showToast("Found no songs in \u{201C}\(file.name)\u{201D}")
                self.chosen = nil
                return
            }
            app.sheet = .importPlaylist(file)
        } catch where !Task.isCancelled {
            app.showToast("\(sentence(for: error))")
            self.chosen = nil
        } catch {
            // Closed while reading
        }
    }
}
