import SwiftUI
import YTMCore

struct PlaylistPickerSheet: View {
    /// One song from its menu, or the songs picked on a page
    let tracks: [Track]

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var playlists: [PlaylistOption]?
    /// Ticked to save to them all at once
    @State private var picked = Set<PlaylistOption.ID>()
    @State private var naming = false
    @State private var title = ""

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .sheetChrome("Save to playlist", dismiss: dismiss, theme: theme)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            saveToPicked()
                            dismiss()
                        }
                        .disabled(picked.isEmpty)
                    }
                }
                .nameAlert("New playlist", field: "Title", isPresented: $naming, text: $title, create: create)
        }
        .presentationDetents([.medium, .large])
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if let playlists {
            // One ternary each, as string extraction skips literals in nested ones
            let has: LocalizedStringResource = tracks.count == 1 ? "Has this song" : "Has these songs"
            PickerList {
                PickerRow(title: "New playlist", new: true) {
                    title = ""
                    naming = true
                }
                ForEach(playlists) { playlist in
                    let pick: LocalizedStringResource? = picked.contains(playlist.id) ? "Picked" : nil
                    let tick: LocalizedStringResource? = playlist.contains ? has : pick
                    PickerRow(title: "\(playlist.title)", tick: tick) {
                        if picked.remove(playlist.id) == nil { picked.insert(playlist.id) }
                    }
                    .disabled(playlist.contains)
                }
                let empty: LocalizedStringResource? = playlists.isEmpty ? "You have no playlists of your own yet." : nil
                let note: LocalizedStringResource? = app.isSignedIn ? empty : "Kept on this phone. Sign in to save to your playlists on YouTube."
                if let note {
                    Text(note)
                        .scaledFont(14)
                        .foregroundStyle(theme.textSecondary)
                        .padding(12)
                }
            }
        } else {
            PickerBones()
        }
    }

    /// Each song once, as copies of one in a playlist share an ID and YouTube refuses an add naming one twice
    private var ids: [String] {
        var seen = Set<String>()
        return tracks.map(\.id).filter { seen.insert($0).inserted }
    }

    private func load() async {
        guard app.isSignedIn else {
            await app.locals.load()
            playlists = app.locals.library.options(adding: ids)
            return
        }
        await app.loadOrDismiss(dismiss, failure: { "Couldn't load your playlists: \($0)" }) {
            playlists = try await app.api.playlists(adding: ids)
        }
    }

    /// One after another, as YouTube takes edits in turn, then one toast for the lot naming any that failed
    /// A new playlist goes last, in the same toast
    private func saveToPicked(named new: String? = nil) {
        let (app, ids, tracks) = (app, ids, tracks)
        var steps: [(title: String, run: () async throws -> Void)] = (playlists ?? []).filter { picked.contains($0.id) }.map { playlist in
            (title: playlist.title, run: {
                // YouTube's IDs are never UUIDs
                if let local = UUID(uuidString: playlist.id) { return try app.addLocally(tracks, to: local) }
                try await app.api.addMissing(to: playlist.id, videoIds: ids)
                // Shown afresh, with the song, when next opened.
                app.forget(.playlist(playlist.id))
            })
        }
        if let new {
            let local = !app.isSignedIn
            steps.append((title: new, run: {
                guard !local else { return try app.createLocally(new, with: tracks) }
                _ = try await app.api.createPlaylist(title: new, videoIds: ids)
                app.forget(.library)
                app.forget(.libraryPlaylists)
            }))
        }
        guard !steps.isEmpty else { return }
        Task { [steps] in
            var failed: [String] = []
            var reason = ""
            for step in steps {
                do {
                    try await step.run()
                } catch {
                    if failed.isEmpty { reason = sentence(for: error) }
                    failed.append("\u{201C}\(step.title)\u{201D}")
                }
            }
            if !failed.isEmpty {
                app.showToast("Couldn't save to \(ListFormatter.localizedString(byJoining: failed)): \(reason)")
            } else if let only = steps.first, steps.count == 1 {
                app.showToast("Saved to \u{201C}\(only.title)\u{201D}")
            } else {
                app.showToast("Saved to \(steps.count) playlists")
            }
        }
    }

    private func create() {
        // The ones ticked too, so making one never drops them
        saveToPicked(named: title.trimmingCharacters(in: .whitespaces))
        dismiss()
    }
}

/// Makes an empty playlist from Library's Playlists header
struct NewPlaylistButton: View {
    @Environment(AppModel.self) private var app
    @State private var naming = false
    @State private var title = ""

    var body: some View {
        IconButton(icon: .add) {
            title = ""
            naming = true
        }
        .accessibilityLabel("New playlist")
        .nameAlert("New playlist", field: "Title", isPresented: $naming, text: $title) { app.createPlaylist(named: title) }
    }
}
