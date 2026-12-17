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
    private nonisolated static let zeroByte: [UInt8] = [0]

    fileprivate nonisolated enum Payload: Sendable {
        case items([Item])
        case tracks([Track])
    }

    fileprivate nonisolated struct DownloadStamp: Equatable, Sendable {
        let id: String
        let title: String
        let byline: String

        init(_ track: Track) {
            id = track.id
            title = track.title
            byline = track.byline
        }
    }

    /// Monotonic stamp so rapid updates coalesce in exact order
    private static var nextSequence: UInt64 = 0

    static func show(_ items: [Item], in list: List) {
        nextSequence &+= 1
        let sequence = nextSequence
        Task(priority: .utility) {
            await SpotlightQueue.shared.enqueue(.items(items), in: list, sequence: sequence)
        }
    }

    /// Maps downloaded tracks off the main actor before indexing
    static func showDownloads(_ tracks: [Track]) {
        nextSequence &+= 1
        let sequence = nextSequence
        Task(priority: .utility) {
            await SpotlightQueue.shared.enqueue(.tracks(tracks), in: .downloads, sequence: sequence)
        }
    }

    /// Sorts and hashes off the main actor so `SpotlightQueue` can skip unchanged updates before touching CoreSpotlight
    @concurrent
    fileprivate nonisolated static func prepare(_ payload: Payload) async -> (items: [Item], digest: Data) {
        let raw: [Item] = switch payload {
        case .items(let items): items
        case .tracks(let tracks): tracks.map { Item(link: $0.link, title: $0.title, subtitle: $0.byline) }
        }
        // Sorted, as downloads come from a dictionary whose order changes every launch
        let items = raw.sorted { $0.link < $1.link }
        var hash = SHA256()
        for item in items {
            feed(item.link, into: &hash)
            feed(item.title, into: &hash)
            feed(item.subtitle, into: &hash)
        }
        return (items, Data(hash.finalize()))
    }

    /// Rewritten only when it differs from last time, the digest kept as the index's own state so a system reset reindexes
    @concurrent
    fileprivate nonisolated static func replace(_ items: [Item], digest: Data, in list: List) async -> Bool {
        guard CSSearchableIndex.isIndexingAvailable() else { return false }
        let index = CSSearchableIndex(name: list.rawValue)
        if (try? await index.fetchLastClientState()) == digest { return true }
        queueBatch(items, in: list, on: index)
        // A failed batch leaves the old digest, so the next change tries the whole list again
        do {
            try await index.endBatch(withClientState: digest)
            return true
        } catch {
            return false
        }
    }

    private nonisolated static func feed(_ text: String, into hash: inout SHA256) {
        var copy = text
        copy.withUTF8 { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        hash.update(data: zeroByte)
    }

    /// Kept synchronous as awaiting inside an open batch could wait on the batch's own end, and the end reports for the lot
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
        if !isRestored {
            for await restored in Observations({ self.isRestored }) where restored { break }
        }
        // Let launch UI and resume playback settle before checking Spotlight's digest
        do {
            try await Task.sleep(for: .seconds(2))
        } catch {
            return
        }
        let downloads = player.downloads
        var lastEmitted: [Spotlight.DownloadStamp]?
        for await tracks in Observations({ downloads.downloadedTracks }) {
            guard let tracks else { continue }
            let stamp = tracks.map(Spotlight.DownloadStamp.init)
            guard stamp != lastEmitted else { continue }
            lastEmitted = stamp
            Spotlight.showDownloads(tracks)
            do {
                try await Task.sleep(for: Spotlight.settle)
            } catch {
                return
            }
        }
    }
}

/// Coalesces Spotlight updates per list off the main actor so bursts index only the newest snapshot
private actor SpotlightQueue {
    static let shared = SpotlightQueue()

    private var latestSequence: [Spotlight.List: UInt64] = [:]
    private var pending: [Spotlight.List: Spotlight.Payload] = [:]
    private var running: Set<Spotlight.List> = []
    /// Cached after the initial CoreSpotlight check so repeat emissions avoid XPC round-trips
    private var lastDigest: [Spotlight.List: Data] = [:]

    func enqueue(_ payload: Spotlight.Payload, in list: Spotlight.List, sequence: UInt64) {
        if let latest = latestSequence[list], sequence < latest { return }
        latestSequence[list] = sequence
        pending[list] = payload
        guard running.insert(list).inserted else { return }
        Task(priority: .utility) {
            await self.drain(list)
        }
    }

    private func drain(_ list: Spotlight.List) async {
        while let payload = pending.removeValue(forKey: list) {
            let (items, digest) = await Spotlight.prepare(payload)
            if lastDigest[list] == digest { continue }
            if await Spotlight.replace(items, digest: digest, in: list) {
                lastDigest[list] = digest
            }
        }
        running.remove(list)
    }
}
