import SwiftUI
import YTMCore

struct PlaylistPickerSheet: View {
    let track: Track

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var playlists: [PlaylistOption]?
    @State private var naming = false
    @State private var title = ""

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .sheetChrome("Save to playlist", dismiss: dismiss, theme: theme)
                .alert("New playlist", isPresented: $naming) {
                    TextField("Title", text: $title)
                    Button("Cancel", role: .cancel) {}
                    Button("Create", action: create)
                        .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
        }
        .presentationDetents([.medium, .large])
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if !app.isSignedIn {
            VStack(spacing: 20) {
                Text("Sign in to save songs to your playlists.")
                    .scaledFont(15)
                    .foregroundStyle(theme.textSecondary)
                    .multilineTextAlignment(.center)
                PillButton(title: "Sign in", primary: true) { app.sheet = .signIn }
            }
            .padding(24)
        } else if let playlists {
            PickerList {
                PickerRow(title: "New playlist", new: true) { naming = true }
                ForEach(playlists) { playlist in
                    PickerRow(title: "\(playlist.title)", tick: playlist.contains ? "Has this song" : nil) { add(to: playlist) }
                }
                if playlists.isEmpty {
                    Text("You have no playlists of your own yet.")
                        .scaledFont(14)
                        .foregroundStyle(theme.textSecondary)
                        .padding(12)
                }
            }
        } else {
            PickerBones()
        }
    }

    private func load() async {
        guard app.isSignedIn else { return }
        do {
            playlists = try await app.api.playlists(adding: track.id)
        } catch let error where !Task.isCancelled {
            app.showToast("Couldn't load your playlists: \(sentence(for: error))")
            dismiss()
        } catch {
            // Closed while loading.
        }
    }

    private func add(to playlist: PlaylistOption) {
        dismiss()
        guard !playlist.contains else {
            app.showToast("Already in \u{201C}\(playlist.title)\u{201D}")
            return
        }
        save(to: playlist.title) { [app, id = track.id] in
            try await app.api.addToPlaylist(playlist.id, videoIds: [id])
            // Shown afresh, with the song, when next opened.
            app.forget(.playlist(playlist.id))
        }
    }

    private func create() {
        let title = title.trimmingCharacters(in: .whitespaces)
        dismiss()
        save(to: title) { [app, id = track.id] in
            _ = try await app.api.createPlaylist(title: title, videoIds: [id])
            app.forget(.library)
            app.forget(.libraryPlaylists)
        }
    }

    /// Runs a save past the sheet's closing, then says how it went.
    private func save(to title: String, _ work: @escaping () async throws -> Void) {
        let app = app
        Task {
            do {
                try await work()
                app.showToast("Saved to \u{201C}\(title)\u{201D}")
            } catch {
                app.showToast("Couldn't save to \u{201C}\(title)\u{201D}: \(sentence(for: error))")
            }
        }
    }
}
