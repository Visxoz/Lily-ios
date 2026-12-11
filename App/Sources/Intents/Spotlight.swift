import CoreSpotlight
import CryptoKit
import Foundation
import Observation
import UniformTypeIdentifiers
import YTMCore

/// Library playlists and downloaded songs in Spotlight, each result's ID its YouTube Music link so it opens as one
enum Spotlight {
    nonisolated enum List: String, Sendable {
        case playlists, downloads
    }

    nonisolated struct Item: Sendable {
        let link: String
        let title: String
        let subtitle: String
    }

    /// Long enough that a burst of finished downloads rewrites the list once
    static let settle = Duration.seconds(10)
    private nonisolated static let batchSize = 500

    /// One rewrite at a time, so a sign-out's clear never lands after the next account's list
    private static var queue: Task<Void, Never>?

    static func show(_ items: [Item], in list: List) {
        queue = Task { [previous = queue] in
            await previous?.value
            await replace(items, in: list)
        }
    }

    /// Rewritten only when it differs from last time, the digest kept as the index's own state so a system reset reindexes
    @concurrent
    private nonisolated static func replace(_ items: [Item], in list: List) async {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        // Sorted, as downloads come from a dictionary whose order changes every launch
        let items = items.sorted { $0.link < $1.link }
        var hash = SHA256()
        for item in items {
            for part in [item.link, item.title, item.subtitle] { hash.update(data: Data((part + "\u{0}").utf8)) }
        }
        let digest = Data(hash.finalize())
        let index = CSSearchableIndex(name: list.rawValue)
        guard (try? await index.fetchLastClientState()) != digest else { return }
        queueBatch(items, in: list, on: index)
        // A failed batch leaves the old digest, so the next change tries the whole list again
        try? await index.endBatch(withClientState: digest)
    }

    /// Kept synchronous: awaiting each call inside an open batch could wait on the batch's own end, and the end reports for the lot
    private nonisolated static func queueBatch(_ items: [Item], in list: List, on index: CSSearchableIndex) {
        let type: UTType = list == .playlists ? .playlist : .audio
        index.beginBatch()
        index.deleteSearchableItems(withDomainIdentifiers: [list.rawValue], completionHandler: nil)
        for start in stride(from: 0, to: items.count, by: batchSize) {
            let batch = items[start..<min(start + batchSize, items.count)].map { item in
                let attributes = CSSearchableItemAttributeSet(contentType: type)
                attributes.title = item.title
                attributes.contentDescription = item.subtitle
                let searchable = CSSearchableItem(uniqueIdentifier: item.link, domainIdentifier: list.rawValue, attributeSet: attributes)
                // Items otherwise lapse after a month, and these are only rewritten on a change
                searchable.expirationDate = .distantFuture
                return searchable
            }
            index.indexSearchableItems(batch, completionHandler: nil)
        }
    }
}

extension AppModel {
    /// Library's playlists, from whichever of its pages lists them whole
    func indexPlaylists(_ page: Page, for route: Route) {
        let sections: [YTMCore.Section]
        switch route {
        case .library:
            // A shelf linking to more is only a preview
            guard let shelf = page.sections.first(where: { LibraryList($0, on: .library) == .playlists }), shelf.more == nil else { return }
            sections = [shelf]
        case .libraryPlaylists:
            sections = page.sections
        default:
            return
        }
        let items = sections.flatMap { section -> [Spotlight.Item] in
            guard case .cards(let list) = section else { return [] }
            return list.cards.compactMap { card in
                card.route?.link.map { Spotlight.Item(link: $0, title: card.title, subtitle: card.subtitle) }
            }
        }
        Spotlight.show(items, in: .playlists)
    }

    /// Keeps downloaded songs in Spotlight for as long as the app runs
    func indexDownloads() async {
        for await restored in Observations({ self.isRestored }) where restored { break }
        let downloads = player.downloads
        for await tracks in Observations({ downloads.downloadedTracks }) {
            guard let tracks else { continue }
            Spotlight.show(tracks.map { Spotlight.Item(link: $0.link, title: $0.title, subtitle: $0.byline) }, in: .downloads)
            do {
                try await Task.sleep(for: Spotlight.settle)
            } catch {
                return
            }
        }
    }
}
