import Foundation
import YTMCore

extension AppModel {
    /// Saves the page's album or playlist to the library, or subscribes to its artist, or undoes that: shown at
    /// once, and put back should YouTube refuse.
    func toggleInLibrary(subscribe: Bool, in model: PageModel) {
        guard let header = model.page?.header else { return }
        let (now, id) = subscribe ? (header.subscribed, header.channelId) : (header.saved, header.playlistId)
        guard let now, let id, !libraryEdits.contains(id) else { return }
        let on = !now
        // Split, a switched tuple extracts only its first string
        let done: LocalizedStringResource = switch (subscribe, on) {
        case (false, true): "Saved to your library"
        case (false, false): "Removed from your library"
        case (true, true): "Subscribed to \(header.title)"
        case (true, false): "Unsubscribed from \(header.title)"
        }
        let failed: (String) -> LocalizedStringResource = switch (subscribe, on) {
        case (false, true): { "Couldn't save it to your library: \($0)" }
        case (false, false): { "Couldn't remove it from your library: \($0)" }
        case (true, true): { "Couldn't subscribe: \($0)" }
        case (true, false): { "Couldn't unsubscribe: \($0)" }
        }
        libraryEdits.insert(id)
        let route = model.route
        let generation = accountGeneration
        showInLibrary(route, model, subscribe: subscribe, id: id, on: on)
        Task { [api] in
            let failure: (any Error)?
            do {
                if subscribe { try await api.setSubscribed(on, channelId: id) } else { try await api.setSaved(on, playlistId: id) }
                failure = nil
            } catch {
                failure = error
            }
            libraryEdits.remove(id)
            // Signed in or out meanwhile: the pages shown are another account's.
            guard generation == accountGeneration else { return }
            // Again on success too, as a load answered before YouTube had the change shows it undone.
            showInLibrary(route, model, subscribe: subscribe, id: id, on: failure == nil ? on : !on)
            if let failure {
                showToast(failed(sentence(for: failure)))
                return
            }
            // The Library pages list what was saved, so they load afresh.
            forget(.library)
            let list = Self.libraryList(of: route)
            if let list { forget(list) }
            if subscribe || list == .libraryAlbums { libraryArtistsChanged(songs: !subscribe) }
            showToast(done)
        }
    }

    /// The cached copy keeps when it was fetched, so it reloads when it would have.
    private func showInLibrary(_ route: Route, _ model: PageModel, subscribe: Bool, id: String, on: Bool) {
        libraryRevisions[route, default: 0] += 1
        _ = pageCache[route]?.page.setInLibrary(subscribe: subscribe, id: id, on: on)
        resave(route)
        _ = model.edit(in: self) { $0.setInLibrary(subscribe: subscribe, id: id, on: on) ? () : nil }
    }

    private static func libraryList(of route: Route) -> Route? {
        switch route {
        case .album: .libraryAlbums
        case .playlist: .libraryPlaylists
        case .artist: .libraryArtists
        case .podcast: .libraryPodcasts
        default: nil
        }
    }

    func isBlocked(_ artist: ArtistRef) -> Bool {
        blocked.contains(where: artist.matches)
    }

    func blockTitle(_ artist: ArtistRef) -> String {
        isBlocked(artist) ? String(localized: "Unblock \(artist.name)") : String(localized: "Block \(artist.name)")
    }

    func toggleBlock(_ artist: ArtistRef) {
        showToast(settings.value.toggleBlock(artist) ? "Blocked \(artist.name)" : "Unblocked \(artist.name)")
    }

    func isBlocked(song track: Track) -> Bool {
        blockedSongIDs.contains(track.id)
    }

    func toggleBlock(song track: Track) {
        showToast(settings.value.toggleBlock(song: track) ? "Blocked \(track.title)" : "Unblocked \(track.title)")
    }

    /// Episodes left part way and not marked listened, last played first, for Library's Podcasts page
    var startedEpisodes: [Track] {
        history.history.tracks.filter { player.hasPlace($0) && !player.isListened($0) }
    }

    /// Pins are the account's, so they wait for it to load
    var canPin: Bool { account != nil }

    func pinTitle(_ card: Card) -> String {
        isPinned(card) ? String(localized: "Unpin from library") : PlayerAction.pin.name
    }

    func isPinned(_ card: Card) -> Bool {
        pinned.contains(where: card.matches)
    }

    func togglePin(_ card: Card) {
        guard let account else { return }
        let pinning = settings.value.togglePin(card, for: account)
        showToast(pinning ? "Pinned to your library" : "Unpinned from your library")
    }

    /// Untouched unless pinned, so the settings' observers aren't woken for nothing.
    func unpin(_ card: Card) {
        guard settings.value.pinned.contains(where: card.matches) else { return }
        settings.value.pinned.removeAll(where: card.matches)
    }
}
