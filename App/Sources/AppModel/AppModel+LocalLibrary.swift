import Foundation
import YTMCore

/// Playlists and saved albums on the phone, offered signed out as YouTube keeps none without an account
extension AppModel {
    func addLocally(_ tracks: [Track], to id: UUID) throws {
        try editLocals { $0.add(tracks, to: id) }
    }

    func createLocally(_ title: String, with tracks: [Track]) throws {
        try editLocals { $0.create(title, with: tracks) }
        offerPlaylistsToSiri()
    }

    func removeLocally(_ tracks: [Track], from id: UUID) {
        locals.edit { $0.remove(tracks, from: id) }
    }

    func renameLocal(_ id: UUID, to title: String) {
        locals.edit { $0.rename(id, to: title) }
        offerPlaylistsToSiri()
    }

    func deleteLocal(_ playlist: LocalPlaylist) {
        guard locals.edit({ $0.delete(playlist.id) }) != nil else { return }
        leave(.localPlaylist(playlist.id))
        offerPlaylistsToSiri()
        showToast("Deleted \u{201C}\(playlist.title)\u{201D}")
    }

    func toggleSavedLocally(_ card: Card) {
        guard let saved = locals.edit({ $0.toggleSaved(card) }) else { return }
        showToast(saved ? "Saved to your library" : "Removed from your library")
    }

    /// Refused until the file is read, as before first unlock
    private func editLocals<R>(_ change: (inout LocalLibrary) -> R) throws {
        guard locals.edit(change) != nil else {
            throw YTMError(.unavailable, String(localized: "Your playlists on this phone haven't loaded yet."))
        }
    }
}

extension Card {
    /// Saved on the phone signed out, uploads left out as they play only signed in
    var savesLocally: Bool {
        (kind == .album || kind == .playlist) && route?.isUpload != true
    }
}
