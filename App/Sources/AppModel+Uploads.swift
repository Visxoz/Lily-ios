import Foundation
import Observation
import YTMCore

/// What Delete from uploads asks about
enum UploadDeletion {
    case song(Track)
    /// The uploaded album the page shows
    case album
}

/// Picked song files, sent one at a time
@Observable
final class UploadBatch {
    let count: Int
    /// The file being sent, from 0
    var at = 0
    /// Its share sent
    var sent = 0.0
    @ObservationIgnored var task: Task<Void, Never>?

    init(count: Int) {
        self.count = count
    }
}

extension AppModel {
    /// YouTube lists an upload only once it has processed it
    static let uploadsListedAfter: Duration = .seconds(10)

    func upload(_ urls: [URL]) {
        guard isSignedIn, uploading == nil, !urls.isEmpty else { return }
        let batch = UploadBatch(count: urls.count)
        let generation = accountGeneration
        uploading = batch
        batch.task = Task { [api] in
            let access = FileAccess(urls)
            let fetched = await FileAccess.read(urls) { _, _, fetched in fetched }
            var sent = false
            var failure: (name: String, error: any Error)?
            for (index, (url, fetched)) in zip(urls, fetched).enumerated() where !Task.isCancelled {
                batch.at = index
                batch.sent = 0
                do {
                    guard fetched else { throw YTMError(.network, String(localized: "The file couldn't be downloaded.")) }
                    try await api.upload(url) { fraction in
                        Task { @MainActor in if batch.at == index { batch.sent = max(batch.sent, fraction) } }
                    }
                    sent = true
                } catch {
                    if failure == nil, !Task.isCancelled { failure = (url.lastPathComponent, error) }
                }
            }
            withExtendedLifetime(access) {}
            if uploading === batch { uploading = nil }
            if let failure {
                showToast("Couldn't upload \u{201C}\(failure.name)\u{201D}: \(sentence(for: failure.error))")
            } else if !Task.isCancelled {
                showToast("Uploaded. Songs show up once YouTube has processed them.")
            }
            guard sent else { return }
            // Not this task, so a cancel after a file went still lists it
            Task {
                try? await Task.sleep(for: Self.uploadsListedAfter)
                guard generation == accountGeneration else { return }
                for route in Route.uploadLists { forget(route) }
                uploadsSent += 1
            }
        }
    }

    func cancelUpload() {
        uploading?.task?.cancel()
        uploading = nil
    }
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
            guard let taken = editPage(route, shown: model, removes: true, { $0.takeUpload(entity) }) else { return }
            sendDelete(
                entity, named: track.title, { [api] in try await api.deleteUpload(entity: entity) },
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
                entity, named: title, { [api] in try await api.deleteUpload(entity: entity) },
                applied: { [self] in
                    leave(route)
                    unpin(Card(kind: .album, id: id, title: title))
                    editLibraryCard(id, kind: .album, on: [.libraryUploadedAlbums]) { cards, at in cards.remove(at: at) }
                    takeUploads(songs, besides: route)
                }
            )
        }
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
