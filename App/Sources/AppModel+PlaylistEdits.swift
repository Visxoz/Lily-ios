import Foundation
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
        sendEdit(
            { [api] in try await api.removeFromPlaylist(id, tracks: [track]) },
            failure: { "Couldn't remove \u{201C}\(track.title)\u{201D}: \($0)" },
            undo: { [self] in editPage(route, shown: model) { $0.putEntry(track, before: taken.next, at: taken.at) } },
            // The Library pages show each playlist's song count; the edited playlist stays cached against YouTube lag
            applied: { [self] in Self.playlistPages.forEach(forget) }
        )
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

    /// Songs picked together, no toast as their rows go
    func removeFromPlaylist(_ tracks: [Track], in model: PageModel) {
        removeEntries(of: tracks, in: model, failure: { "Couldn't remove the songs: \($0)" })
    }

    /// Takes the entries out in one edit, all put back should YouTube refuse
    private func removeEntries(
        of tracks: [Track], in model: PageModel, failure: @escaping (String) -> LocalizedStringResource,
        success: ((Int) -> LocalizedStringResource)? = nil
    ) {
        guard let id = ownPlaylist(model) else { return }
        let route = model.route
        guard let taken = editPage(route, shown: model, { $0.takeEntries(Set(tracks.compactMap(\.setVideoId))) }) else { return }
        let removed = taken.map { $0.track }
        sendEdit(
            { [api] in try await api.removeFromPlaylist(id, tracks: removed) },
            failure: failure,
            success: success?(removed.count),
            undo: { [self] in
                editPage(route, shown: model) { $0.putEntries(taken) }
                guard taken.count > YTMusic.perRequest else { return }
                // Earlier batches may have gone through, so YouTube's list replaces the rows put back
                forget(route)
                Task { await model.refresh(in: self) }
            },
            applied: { [self] in Self.playlistPages.forEach(forget) }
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
            undo: { [self] in editPage(route, shown: model) { $0.shiftEntry(entry, before: moved.next, at: moved.from) } }
        )
    }

    /// Not shown until YouTube has it; a name unchanged or empty does nothing.
    func renamePlaylist(in model: PageModel, to name: String) {
        guard let id = ownPlaylist(model), let old = model.page?.header?.title else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != old else { return }
        sendEdit(
            { [api] in try await api.renamePlaylist(id, title: name) },
            failure: { "Couldn't rename the playlist: \($0)" },
            applied: { [self] in
                editPage(model.route, shown: model) { page -> Void? in page.header?.title = name }
                editLibraryCard(id) { cards, at in cards[at].title = name }
                retitleFiled(id, to: name)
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
        sendDelete(
            id, named: title, { [api] in try await api.deletePlaylist(id) },
            applied: { [self] in
                leave(model.route)
                let card = Card(kind: .playlist, id: id, title: title)
                unpin(card)
                unfile(card)
                editLibraryCard(id) { cards, at in cards.remove(at: at) }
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
        savePlaylist { [player] in await player.saveQueueAsPlaylist() }
    }

    func savePlaylist(_ save: @escaping () async -> Card?) {
        let generation = accountGeneration
        Task {
            guard let card = await save(), generation == accountGeneration else { return }
            editLibraryCards(.playlist, on: Self.playlistPages, seeds: true) { cards in
                guard !cards.contains(where: { $0.id == card.id }) else { return false }
                // First among the account's own, after any Liked music
                cards.insert(card, at: cards.firstIndex { $0.id.hasPrefix("PL") } ?? cards.endIndex)
                return true
            }
            playlistsAdded += 1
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
        Task {
            do {
                try await request()
            } catch {
                if generation == accountGeneration { undo() }
                return showToast(failure(sentence(for: error)))
            }
            if let success { showToast(success) }
            if generation == accountGeneration { applied() }
        }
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
