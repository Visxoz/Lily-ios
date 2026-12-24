import SwiftUI
import YTMCore

struct PlaylistPickerSheet: View {
    /// One song from its menu, or the songs picked on a page
    let tracks: [Track]
    /// Each song once, as copies of one in a playlist share an ID and YouTube refuses an add naming one twice
    private let ids: [String]

    private struct FilterKey: Equatable {
        let query: String
        let loaded: Bool
    }

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var playlists: [PlaylistOption]?
    /// Each playlist's search key, in the same order
    @State private var keys: [String] = []
    /// Cached filtered list, so ticking playlists or typing a new name never refilters
    @State private var shown: [PlaylistOption] = []
    @State private var query = ""
    /// Ticked to save to them all at once
    @State private var picked = Set<PlaylistOption.ID>()
    @State private var naming = false
    @State private var title = ""

    init(tracks: [Track]) {
        self.tracks = tracks
        var seen = Set<String>()
        seen.reserveCapacity(tracks.count)
        var unique: [String] = []
        unique.reserveCapacity(tracks.count)
        for track in tracks where seen.insert(track.id).inserted { unique.append(track.id) }
        ids = unique
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .sheetChrome("Save to playlist", dismiss: dismiss, theme: theme)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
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
        .task(id: FilterKey(query: query, loaded: playlists != nil)) { await filter() }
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
                ForEach(shown) { playlist in
                    let pick: LocalizedStringResource? = picked.contains(playlist.id) ? "Picked" : nil
                    let tick: LocalizedStringResource? = playlist.contains ? has : pick
                    PickerRow(title: "\(playlist.title)", tick: tick) {
                        if picked.remove(playlist.id) == nil { picked.insert(playlist.id) }
                    }
                    .disabled(playlist.contains)
                }
                if shown.isEmpty, !playlists.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .padding(.top, 24)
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
            .scrollDismissesKeyboard(.immediately)
        } else {
            PickerBones()
        }
    }

    private func filter() async {
        guard let playlists else { return }
        let text = query
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            shown = playlists
            return
        }
        let filtered = await offMain { [keys] in
            guard let typed = RowQuery(text) else { return playlists }
            return zip(playlists, keys).compactMap { typed.matches($1) ? $0 : nil }
        }
        guard !Task.isCancelled else { return }
        shown = filtered
    }

    private func load() async {
        let loaded: [PlaylistOption]
        let computedKeys: [String]
        if app.isSignedIn {
            var fetched: [PlaylistOption]?
            await app.loadOrDismiss(dismiss, failure: { "Couldn't load your playlists: \($0)" }) {
                fetched = try await app.api.playlists(adding: ids)
            }
            guard let fetched else { return }
            let titles = fetched.map(\.title)
            // Once, off the main actor, so typing only compares, shown with them so a search never flashes them unfiltered
            computedKeys = await offMain { titles.map(RowQuery.key) }
            loaded = fetched
        } else {
            await app.locals.load()
            let library = app.locals.library
            (loaded, computedKeys) = await offMain { [ids] in
                let options = library.options(adding: ids)
                return (options, options.map { RowQuery.key($0.title) })
            }
        }
        guard !Task.isCancelled else { return }
        let initial: [PlaylistOption]
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty {
            initial = loaded
        } else {
            initial = await offMain {
                guard let parsed = RowQuery(typed) else { return loaded }
                return zip(loaded, computedKeys).compactMap { parsed.matches($1) ? $0 : nil }
            }
            guard !Task.isCancelled else { return }
        }
        keys = computedKeys
        shown = initial
        playlists = loaded
    }

    /// One after another, as YouTube takes edits in turn, then one toast for the lot naming any that failed
    /// A new playlist goes last, in the same toast
    private func saveToPicked(named new: String? = nil) {
        let (app, ids, tracks) = (app, ids, tracks)
        let generation = app.accountGeneration
        var steps: [(title: String, run: () async throws -> Void)] = (playlists ?? []).filter { picked.contains($0.id) }.map { playlist in
            (title: playlist.title, run: {
                // YouTube's IDs are never UUIDs
                if let local = UUID(uuidString: playlist.id) { return try app.addLocally(tracks, to: local) }
                guard generation == app.accountGeneration else { return }
                let added = try await app.api.addMissing(to: playlist.id, videoIds: ids)
                guard generation == app.accountGeneration else { return }
                // Shown afresh, with the song, when next opened
                app.forget(.playlist(playlist.id))
                app.recount(playlist.id, by: added, art: tracks.first { !$0.isUpload }?.thumbnail)
                app.player.downloads.add(tracks, to: .playlist(playlist.id))
            })
        }
        if let new {
            let local = !app.isSignedIn
            steps.append((title: new, run: {
                guard !local else { return try app.createLocally(new, with: tracks) }
                guard generation == app.accountGeneration else { return }
                let art = tracks.first { !$0.isUpload }?.thumbnail
                let recordCreated: (String, Int) -> Void = { id, count in
                    let subtitle = "\(String(localized: "Playlist")) • \(Formatting.songs(count))"
                    app.insertCreatedPlaylist(Card(kind: .playlist, id: id, title: new, subtitle: subtitle, thumbnail: art))
                }
                do {
                    let id = try await app.api.createPlaylist(title: new, videoIds: ids)
                    guard generation == app.accountGeneration else { return }
                    recordCreated(id, ids.count)
                } catch let partial as PartlySaved {
                    if generation == app.accountGeneration { recordCreated(partial.playlistId, partial.saved) }
                    throw partial.reason
                }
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
            // Steps left over from an old account save nothing, so claim nothing
            guard !failed.isEmpty || generation == app.accountGeneration else { return }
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
        saveToPicked(named: title.trimmingCharacters(in: .whitespacesAndNewlines))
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
