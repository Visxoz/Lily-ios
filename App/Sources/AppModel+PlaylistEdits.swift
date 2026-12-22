import Foundation
import os
import YTMCore

/// Edits to the account's own playlists. Songs removed or moved show so at once, and go back should YouTube refuse.
extension AppModel {
    /// The ID of the account's own playlist `model` shows, loaded whole so every entry's place is known.
    func ownPlaylist(_ model: PageModel?) -> String? {
        guard isSignedIn, let model, case .playlist(let id) = model.route, let page = model.page, page.more == nil,
              page.header?.editable == true
        else { return nil }
        return id
    }

    /// Applies `change` to the cached copy and `model`'s page, answering the page's result, else the cache's,
    /// Counted so an older load can't undo it, the copy then fresh as YouTube may lag, unless `renewing` is off and it had expired
    @discardableResult
    func editPage<R>(_ route: Route, shown model: PageModel?, renewing: Bool = true, _ change: (inout Page) -> R?) -> R? {
        pageEdits[route, default: 0] += 1
        var cached: R?
        if var kept = pageCache[route], let result = change(&kept.page) {
            cached = result
            // Always bump version so a screen showing the old copy adopts this one, keeping original age unless renewing
            kept.version = nextPageVersion()
            kept.firstVersion = kept.version
            if renewing { kept.fetchedAt = .now }
            pageCache[route] = kept
            if route == .library { api.saveLibrary(kept.page, fetchedAt: kept.fetchedAt) }
            resave(route)
        } else if pageCache[route].map({ $0.page.more != nil }) ?? true {
            api.pages.remove(route)
        }
        let shown = model.flatMap {
            $0.route == route
                ? $0.edit(in: self, cachedVersion: pageCache[route]?.version, cachedAt: pageCache[route]?.fetchedAt, change)
                : nil
        }
        return shown ?? cached
    }

    func removeFromPlaylist(_ track: Track, in model: PageModel) {
        guard let id = ownPlaylist(model) else { return }
        guard let entry = track.setVideoId else { return showToast("Can't remove the song") }
        let route = model.route
        guard let taken = editPage(route, shown: model, { $0.takeEntry(entry) }) else { return }
        holdEdit(
            "Removed from the playlist", touches: [route],
            failure: { "Couldn't remove \u{201C}\(track.title)\u{201D}: \($0)" },
            send: { [api] in try await api.removeFromPlaylist(id, tracks: [track]) },
            putBack: { [self] _ in editPage(route, shown: model) { $0.putEntry(track, before: taken.next, at: taken.at) } },
            // The Library pages show each playlist's song count, the edited playlist stays cached against YouTube lag
            applied: { [self] in
                recount(id, by: -1)
                updateDownload(from: model, removing: [track])
            }
        )
    }

    /// Once YouTube has the edit, from the page in its own order rather than as sorted
    private func updateDownload(from model: PageModel, removing removed: [Track] = []) {
        guard ownPlaylist(model) != nil, let tracks = (model.ownOrder ?? model.page)?.headerTracks else { return }
        player.downloads.update(model.route, to: tracks, removing: removed)
    }

    /// Moves Library's song count for the playlist, forgetting the pages if YouTube worded it in another language
    func recount(_ id: String, by change: Int, art: String? = nil) {
        guard change != 0 else { return }
        var unread = false
        editLibraryCard(id) { cards, at in
            guard let subtitle = Formatting.recountSongs(cards[at].subtitle, by: change) else {
                unread = true
                return
            }
            cards[at].subtitle = subtitle
            if cards[at].thumbnail == nil { cards[at].thumbnail = art }
        }
        if unread { Self.playlistPages.forEach(forget) }
    }

    /// How many later copies of songs the playlist holds, nil with a toast when none
    func duplicateCount(in model: PageModel) -> Int? {
        let count = model.duplicates.count
        guard count == 0 else { return count }
        showToast("No duplicates in the playlist")
        return nil
    }

    /// Keeps the first of each song, found again so edits since the count are taken in
    func removeDuplicates(in model: PageModel) {
        let extras = model.duplicates
        guard !extras.isEmpty else { return }
        removeEntries(of: extras, in: model, failure: { "Couldn't remove the duplicates: \($0)" }) { "Removed \($0) duplicates" }
    }

    /// Songs picked together
    func removeFromPlaylist(_ tracks: [Track], in model: PageModel) {
        removeEntries(of: tracks, in: model, failure: { "Couldn't remove the songs: \($0)" }) { "Removed \($0) songs" }
    }

    /// Takes the entries out in one edit, all put back on Undo or should YouTube refuse
    private func removeEntries(
        of tracks: [Track], in model: PageModel, failure: @escaping (String) -> LocalizedStringResource,
        message: (Int) -> LocalizedStringResource
    ) {
        guard let id = ownPlaylist(model) else { return }
        let route = model.route
        guard let taken = editPage(route, shown: model, { $0.takeEntries(Set(tracks.compactMap(\.setVideoId))) }) else { return }
        let removed = taken.map { $0.track }
        holdEdit(
            message(removed.count), touches: [route], failure: failure,
            send: { [api] in try await api.removeFromPlaylist(id, tracks: removed) },
            putBack: { [self] refused in
                editPage(route, shown: model) { $0.putEntries(taken) }
                guard refused, taken.count > YTMusic.perRequest else { return }
                // Earlier batches may have gone through, so YouTube's list replaces the rows put back
                forget(route)
                Task { await model.refresh(in: self) }
            },
            applied: { [self] in
                recount(id, by: -removed.count)
                updateDownload(from: model, removing: removed)
            }
        )
    }

    /// Moves the entry, as dragged, to where the song at `target` is.
    func moveInPlaylist(_ entry: String, to target: Int, in model: PageModel) {
        guard let id = ownPlaylist(model), let page = model.page else { return }
        let tracks = page.headerTracks
        guard let from = tracks.firstIndex(where: { $0.setVideoId == entry }) else { return }
        let to = min(max(target, 0), tracks.count - 1)
        guard from != to else { return }
        guard let successor = page.successor(from: from, to: to) else { return showToast("Can't move the song there") }
        let route = model.route
        guard let moved = editPage(route, shown: model, { $0.shiftEntry(entry, before: successor.entry, at: to) }) else { return }
        sendEdit(
            { [api] in try await api.moveInPlaylist(id, entry: entry, before: successor.entry) },
            failure: { "Couldn't move the song: \($0)" },
            // Back before the entry it followed.
            undo: { [self] in editPage(route, shown: model) { $0.shiftEntry(entry, before: moved.next, at: moved.from) } },
            applied: { [self] in updateDownload(from: model) }
        )
    }

    /// Not shown until YouTube has it, only what changed goes, so a multi-line description left alone survives
    func editPlaylistDetails(in model: PageModel, name: String, description: String) {
        guard let id = ownPlaylist(model), let header = model.page?.header else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let renamed = name == header.title ? nil : name
        let described = description == (header.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines) ? nil : description
        // A blank name still goes, so the refusal says why rather than the edit vanishing
        guard renamed != nil || described != nil else { return }
        sendEdit(
            { [api] in try await api.editPlaylistDetails(id, title: renamed, description: described) },
            failure: { renamed == nil ? "Couldn't change the playlist's description: \($0)" : "Couldn't rename the playlist: \($0)" },
            applied: { [self] in
                editPage(model.route, shown: model) { page -> Void? in
                    if let renamed { page.header?.title = renamed }
                    if let described { page.header?.description = described.isEmpty ? nil : described }
                    return ()
                }
                guard let renamed else { return }
                editLibraryCard(id) { cards, at in cards[at].title = renamed }
                retitleFiled(id, to: renamed)
            }
        )
    }

    /// Not shown until YouTube has it.
    func setPrivacy(_ privacy: PlaylistPrivacy, in model: PageModel) {
        guard let id = ownPlaylist(model), model.page?.header?.privacy != privacy else { return }
        let shown: LocalizedStringResource = switch privacy {
        case .public: "Anyone can find the playlist now"
        case .unlisted: "Anyone with the link can see the playlist now"
        case .private: "Only you can see the playlist now"
        }
        sendEdit(
            { [api] in try await api.setPrivacy(privacy, ofPlaylist: id) },
            failure: { "Couldn't change who can see the playlist: \($0)" },
            success: shown,
            applied: { [self] in editPage(model.route, shown: model) { page -> Void? in page.header?.privacy = privacy } }
        )
    }

    /// A download of it stays, as removing that is the user's to choose
    func deletePlaylist(in model: PageModel) {
        guard let id = ownPlaylist(model), let title = model.page?.header?.title, !libraryEdits.contains(id) else { return }
        // Until it settles, so a second tap finds it
        libraryEdits.insert(id)
        let route = model.route
        let stack = navigation(for: tab)
        let shown = stack.routes
        leave(route)
        let left = stack.routes
        var places: [(route: Route, at: Int, card: Card)] = []
        for page in Self.playlistPages {
            editLibraryCard(id, on: [page]) { cards, at in places.append((page, at, cards.remove(at: at))) }
        }
        holdEdit(
            "Deleted \u{201C}\(title)\u{201D}", touches: Set(Self.playlistPages + [route]),
            failure: { "Couldn't delete \u{201C}\(title)\u{201D}: \($0)" },
            send: { [self, api] in
                // Refused or not, and for any account
                defer { libraryEdits.remove(id) }
                try await api.deletePlaylist(id)
            },
            putBack: { [self, places] _ in
                libraryEdits.remove(id)
                for place in places {
                    var restored = false
                    editLibraryCards(.playlist, on: [place.route]) { cards in
                        // Podcasts' section holds playlist cards too, so only a section of real playlists takes it back
                        guard cards.contains(where: { $0.kind == .playlist && !$0.isPodcast }) else { return false }
                        restored = true
                        guard !cards.contains(where: { $0.kind == .playlist && $0.id == id }) else { return false }
                        cards.insert(place.card, at: min(place.at, cards.count))
                        return true
                    }
                    // Its section emptied with it, so YouTube's copy brings it back instead
                    if !restored { forget(place.route) }
                }
                // Back on the playlist, unless the user has gone elsewhere since
                if stack.routes == left { stack.routes = shown }
            },
            applied: { [self] in
                // Again, as a load during the hold may have brought it back
                leave(route)
                editLibraryCard(id) { cards, at in cards.remove(at: at) }
                let card = Card(kind: .playlist, id: id, title: title)
                unpin(card)
                unfile(card)
                forgetLibrarySearches()
            }
        )
    }

    func createPlaylist(named title: String) {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        savePlaylist { [self, api] in
            do {
                let id = try await api.createPlaylist(title: name)
                showToast("Created \u{201C}\(name)\u{201D}")
                let subtitle = "\(String(localized: "Playlist")) • \(Formatting.songs(0))"
                return Card(kind: .playlist, id: id, title: name, subtitle: subtitle)
            } catch {
                showToast("Couldn't create the playlist: \(sentence(for: error))")
                return nil
            }
        }
    }

    func saveQueueAsPlaylist() {
        guard let queue = player.queuePlaylist else { return }
        savePlaylist { [player] in await player.saveQueueAsPlaylist(queue) }
    }

    func insertCreatedPlaylist(_ card: Card) {
        editLibraryCards(.playlist, on: Self.playlistPages, seeds: true) { cards in
            guard !cards.contains(where: { $0.id == card.id }) else { return false }
            // First among the account's own, after any Liked music
            cards.insert(card, at: cards.firstIndex { $0.id.hasPrefix("PL") } ?? cards.endIndex)
            return true
        }
        forgetLibrarySearches()
        playlistsAdded += 1
    }

    func savePlaylist(_ save: @escaping () async -> Card?) {
        let generation = accountGeneration
        Task {
            guard let card = await save(), generation == accountGeneration else { return }
            insertCreatedPlaylist(card)
        }
    }

    /// `undo` on refusal and `applied` on success run only for the account that asked
    func sendEdit(
        _ request: @escaping () async throws -> Void,
        failure: @escaping (String) -> LocalizedStringResource,
        success: LocalizedStringResource? = nil,
        undo: @escaping () -> Void = {},
        applied: @escaping () -> Void = {}
    ) {
        let generation = accountGeneration
        Task { await settleEdit(request, of: generation, failure: failure, success: success, undo: undo, applied: applied) }
    }

    /// `undo` on refusal and `applied` on success run only while the account is still `generation`'s
    func settleEdit(
        _ request: () async throws -> Void, of generation: Int, failure: (String) -> LocalizedStringResource,
        success: LocalizedStringResource? = nil, held: Bool = false, undo: () -> Void, applied: () -> Void
    ) async {
        do {
            try await request()
        } catch {
            if generation == accountGeneration { undo() }
            let message = failure(sentence(for: error))
            // A held edit's refusal stays quiet while a later one's Undo shows, as toasting would cost it that Undo
            if held, let shown = toastEdit, toast != nil, heldEdits[shown] != nil {
                return Self.editLog.notice("\(String(localized: message), privacy: .private)")
            }
            return showToast(message)
        }
        if let success { showToast(success) }
        if generation == accountGeneration { applied() }
    }

    /// One delete per playlist or upload at a time, as a second is refused and would put a deleted row back
    func sendDelete(
        _ id: String, named title: String, _ request: @escaping () async throws -> Void, undo: @escaping () -> Void = {},
        applied: @escaping () -> Void
    ) {
        // Before the request starts, so a second tap finds it
        libraryEdits.insert(id)
        sendEdit(
            { [self] in
                // Refused or not, and for any account
                defer { libraryEdits.remove(id) }
                try await request()
            },
            failure: { "Couldn't delete \u{201C}\(title)\u{201D}: \($0)" },
            success: "Deleted \u{201C}\(title)\u{201D}",
            undo: undo,
            applied: applied
        )
    }

    static let playlistPages: [Route] = [.library, .libraryPlaylists]
    private static let editLog = Logger(subsystem: "Lily", category: "edits")

    func editLibraryCard(
        _ id: String, kind: CardKind = .playlist, on routes: [Route] = AppModel.playlistPages, _ edit: (inout [Card], Int) -> Void
    ) {
        editLibraryCards(kind, on: routes) { cards in
            guard let at = cards.firstIndex(where: { $0.kind == kind && $0.id == id }) else { return false }
            edit(&cards, at)
            return true
        }
    }

    /// Shows a change to the cards of `kind` on `routes` and their saved copies at once, as YouTube's lists can take a
    /// moment to, `edit` answers whether it changed a section's cards, `seeds` starting Library's Playlists if it has none
    private func editLibraryCards(_ kind: CardKind, on routes: [Route], seeds: Bool = false, _ edit: (inout [Card]) -> Bool) {
        for route in routes {
            // An expired copy stays expired, rather than passing an old Library off as current.
            editPage(route, shown: nil, renewing: false) { page -> Void? in
                var found = false
                for index in page.sections.indices {
                    guard case .cards(var section) = page.sections[index], section.cards.contains(where: { $0.kind == kind }),
                          edit(&section.cards)
                    else { continue }
                    page.sections[index] = .cards(section)
                    found = true
                }
                // Library lists no Playlists before the account's first, Liked music having its own chip
                var cards: [Card] = []
                if !found, seeds, route == .library, edit(&cards),
                   let section = Section.cards(String(localized: "Playlists"), cards, layout: .grid) {
                    page.sections.insert(section, at: 0)
                    found = true
                }
                return found ? () : nil
            }
        }
    }
}
