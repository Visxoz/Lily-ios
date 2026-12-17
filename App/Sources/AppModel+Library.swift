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
            // Only forget the affected list and patch Library in place where possible
            let list = Self.libraryList(of: route)
            if let list { forget(list) }
            updateLibraryShelf(for: route, header: header, list: list, id: id, added: on)
            if subscribe || list == .libraryAlbums { libraryArtistsChanged(songs: !subscribe) }
            showToast(done)
        }
    }

    /// `track`'s library state, known only for the playing song
    func songLibrary(of track: Track) -> SongLibrary? {
        guard songLibraryAt != nil, let known = songLibrary, known.id == track.id, known.generation == accountGeneration else { return nil }
        return known.library
    }

    private static let songLibraryTTL: Duration = .seconds(600)
    private static let songLibrarySettle: Duration = .milliseconds(1_500)

    private func canFetchSongLibrary(for track: Track) -> Bool {
        isSignedIn && !track.isEpisode && !track.isUpload && !libraryEdits.contains(track.id)
            && player.downloads.online != false && !player.downloads.constrained && !player.isPlayingStorySoundtrack
    }

    /// Asked in the foreground, settled past skips and skipped in Low Data Mode, trusted for ten minutes
    func followSongLibrary(of track: Track?) async {
        guard let track, canFetchSongLibrary(for: track) else { return }
        let generation = accountGeneration
        if let known = songLibrary, let at = songLibraryAt, known.id == track.id, known.generation == generation,
           at.duration(to: .now) < Self.songLibraryTTL {
            return
        }
        // Let rapid skips settle before asking YouTube for the track's library state
        do {
            try await Task.sleep(for: Self.songLibrarySettle, tolerance: .milliseconds(250))
        } catch {
            return
        }
        guard !Task.isCancelled, generation == accountGeneration,
              player.current?.id == track.id, canFetchSongLibrary(for: track)
        else { return }
        guard let library = try? await api.songLibrary(videoId: track.id), !Task.isCancelled, generation == accountGeneration,
              player.current?.id == track.id, !libraryEdits.contains(track.id)
        else { return }
        songLibraryAt = .now
        if songLibrary?.id != track.id || songLibrary?.generation != generation || songLibrary?.library != library {
            songLibrary = (track.id, generation, library)
        }
    }

    /// Shown at once, and put back should YouTube refuse
    func toggleSongLibrary(_ track: Track) {
        guard var known = songLibrary, known.id == track.id, known.generation == accountGeneration,
              libraryEdits.insert(track.id).inserted
        else { return }
        let (token, wasSaved, generation) = (known.library.toggle, known.library.saved, known.generation)
        known.library.saved = !wasSaved
        songLibrary = known
        Task { [api] in
            let failure: (any Error)?
            do {
                try await api.setSongLibrary(token: token)
                failure = nil
            } catch {
                failure = error
            }
            libraryEdits.remove(track.id)
            guard generation == accountGeneration else { return }
            if songLibrary?.id == track.id {
                let next = failure == nil ? !wasSaved : wasSaved
                if songLibrary?.library.saved != next { songLibrary?.library.saved = next }
                songLibraryAt = .now
            } else if songLibrary == nil, player.current?.id == track.id {
                Task { await followSongLibrary(of: track) }
            }
            if let failure {
                let reason = sentence(for: failure)
                showToast(wasSaved ? "Couldn't remove it from your library: \(reason)" : "Couldn't save it to your library: \(reason)")
                return
            }
            librarySongsChanged(track: track, added: !wasSaved)
            showToast(wasSaved ? "Removed from your library" : "Saved to your library")
        }
    }

    /// Updates the matching shelf in the cached Library page in place where possible, avoiding a 5-shelf wipe
    private func updateLibraryShelf(for route: Route, header: PageHeader, list: Route?, id: String, added: Bool) {
        guard let list, let libraryList = LibraryList(list) else {
            forget(.library)
            return
        }
        // Hidden podcasts aren't shown on Library at all
        if libraryList == .podcasts, hidesPodcasts { return }
        guard pageCache[.library] != nil, var card = Card(pinning: route, header) else {
            forget(.library)
            return
        }
        if added {
            if librarySorts[libraryList, default: .added] != .added {
                forget(.library)
                return
            }
            if case .album = route {
                // Match YouTube's album card subtitle so local artist and year sorts stay accurate
                guard !header.label.isEmpty, !header.subtitle.isEmpty, let year = Self.albumYear(in: header.meta) else {
                    forget(.library)
                    return
                }
                card.subtitle = "\(header.label) • \(header.subtitle) • \(year)"
            }
        }
        var needsForget = false
        let updated: Void? = editPage(.library, shown: nil, renewing: false) { page -> Void? in
            for index in page.sections.indices {
                guard case .cards(var section) = page.sections[index],
                      LibraryList(page.sections[index], on: .library) == libraryList
                else { continue }
                if added {
                    if !section.cards.contains(where: { $0.id == card.id || $0.id == id }) {
                        section.cards.insert(card, at: 0)
                    }
                    page.sections[index] = .cards(section)
                    return ()
                }
                section.cards.removeAll { $0.id == card.id || $0.id == id }
                if section.cards.isEmpty {
                    if section.more == nil {
                        page.sections.remove(at: index)
                        return ()
                    }
                    needsForget = true
                    return nil
                }
                page.sections[index] = .cards(section)
                return ()
            }
            return nil
        }
        if needsForget || updated == nil && added {
            forget(.library)
        }
    }

    private static func albumYear(in meta: String) -> String? {
        let head = meta.range(of: " • ").map { meta[..<$0.lowerBound] } ?? meta[...]
        let first = head.trimmingCharacters(in: .whitespaces)
        guard first.utf8.count == 4, first.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
        return first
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
        blockedIndex.contains(artist)
    }

    func blockTitle(_ artist: ArtistRef) -> String {
        isBlocked(artist) ? String(localized: "Unblock \(artist.name)") : String(localized: "Block \(artist.name)")
    }

    func toggleBlock(_ artist: ArtistRef) {
        showToast(settings.value.toggleBlock(artist) ? "Blocked \(artist.name)" : "Unblocked \(artist.name)")
    }

    /// One still held by the AI list before one spared, none blocked by hand as sparing can't unblock it
    func aiListedArtist(of track: Track) -> ArtistRef? {
        guard blockAI else { return nil }
        let open = track.artists.filter { !isBlocked($0) }
        if let held = open.first(where: { settings.isAIListed($0) && !isSpared($0) }) { return held }
        // YouTube's own label is spared by any one artist, so the spared one is offered back first
        if settings.isAITagged(track) { return open.first(where: isSpared) ?? open.first }
        // Only one the list names now, or un-sparing would claim a block that never comes
        return open.first { settings.isAIListed($0) && isSpared($0) }
    }

    func isSpared(_ artist: ArtistRef) -> Bool {
        sparedIndex.contains(artist)
    }

    func spareTitle(_ artist: ArtistRef) -> String {
        isSpared(artist) ? String(localized: "Mark \(artist.name) as AI") : String(localized: "Mark \(artist.name) as not AI")
    }

    /// Sparing unblocks the list's hold alone, so its toasts are blocking's
    func toggleSpared(_ artist: ArtistRef) {
        let sparing = !isSpared(artist)
        if sparing { settings.value.sparedArtists.append(artist) } else { settings.value.sparedArtists.removeAll(where: artist.matches) }
        showToast(sparing ? "Unblocked \(artist.name)" : "Blocked \(artist.name)")
    }

    func isBlocked(song track: Track) -> Bool {
        blockedSongIDs.contains(track.id)
    }

    func toggleBlock(song track: Track) {
        showToast(settings.value.toggleBlock(song: track) ? "Blocked \(track.title)" : "Unblocked \(track.title)")
    }

    /// Keeps it off Speed dial for good, with an Undo in case it was a slip
    func hideFromSpeedDial(_ card: Card) {
        settings.value.hideFromSpeedDial(card)
        showToast("Removed from Speed dial") { [self] in restoreToSpeedDial(card) }
    }

    func restoreToSpeedDial(_ card: Card) {
        settings.value.hiddenFromSpeedDial.removeAll(where: card.matches)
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
        pinnedKeys.contains(PinKey(kind: card.kind, id: card.id))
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
