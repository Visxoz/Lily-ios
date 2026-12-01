import Foundation
import YTMCore

/// What Delete from uploads asks about
enum UploadDeletion {
    case song(Track)
    /// The uploaded album the page shows
    case album
}

/// A song leaves at once and comes back should YouTube refuse, an album's page closes once deleted
extension AppModel {
    func deleteUpload(_ deletion: UploadDeletion, in model: PageModel) {
        guard isSignedIn else { return }
        let route = model.route
        switch deletion {
        case .song(let track):
            // Another page may list it while its delete is on its way
            guard let entity = track.uploadEntity, !libraryEdits.contains(entity) else { return }
            guard let taken = editPage(route, shown: model, { $0.takeUpload(entity) }) else { return }
            sendDelete(
                entity, named: track.title,
                undo: { [self] in editPage(route, shown: model) { $0.putUpload(taken.track, at: taken.at) } },
                applied: { [self] in
                    unpin(Card(song: track))
                    takeUploads([entity], besides: route)
                    // An album goes with its last song
                    forget(.libraryUploadedAlbums)
                }
            )
        case .album:
            guard case .album(let id) = route, let entity = route.uploadEntity, let page = model.page, let title = page.header?.title,
                  !libraryEdits.contains(entity)
            else { return }
            let known = page.headerTracks.compactMap(\.uploadEntity)
            // None when some are unknown, so every list that may hold them loads afresh
            let songs = known.count == page.headerTracks.count ? known : []
            sendDelete(
                entity, named: title,
                applied: { [self] in
                    leave(route)
                    unpin(Card(kind: .album, id: id, title: title))
                    editLibraryCard(id, kind: .album, on: [.libraryUploadedAlbums]) { cards, at in cards.remove(at: at) }
                    takeUploads(songs, besides: route)
                }
            )
        }
    }

    /// One delete per upload at a time, as a second is refused and would put a deleted row back
    private func sendDelete(_ entity: String, named title: String, undo: @escaping () -> Void = {}, applied: @escaping () -> Void) {
        // Before the request starts, so a second tap finds it
        libraryEdits.insert(entity)
        sendEdit(
            { [self] in
                // Refused or not, and for any account
                defer { libraryEdits.remove(entity) }
                try await api.deleteUpload(entity: entity)
            },
            failure: { "Couldn't delete \u{201C}\(title)\u{201D}: \($0)" },
            success: "Deleted \u{201C}\(title)\u{201D}",
            undo: undo,
            applied: applied
        )
    }

    /// Out of the other upload pages cached at once, as YouTube's may not show the delete yet, an empty list forgets them all
    private func takeUploads(_ entities: [String], besides shown: Route) {
        for route in pageCache.keys where route != shown && route.listsUploadedSongs {
            guard !entities.isEmpty else {
                // Counted, so a load already under way never caches the old list
                pageEdits[route, default: 0] += 1
                forget(route)
                continue
            }
            let taken: Void? = editPage(route, shown: nil, renewing: false) { page -> Void? in
                // Every one taken, not just the first
                entities.map { page.takeUpload($0) != nil }.contains(true) ? () : nil
            }
            guard let page = pageCache[route]?.page else { continue }
            // Forgotten where they may lie in a batch not loaded or on rows read from disk without entities
            let unseen = page.more != nil && (taken == nil || entities.count > 1)
            if unseen || page.headerTracks.contains(where: { $0.uploadEntity == nil }) { forget(route) }
        }
        // Uploaded artists' cards count songs
        forget(.libraryUploadedArtists)
    }
}
