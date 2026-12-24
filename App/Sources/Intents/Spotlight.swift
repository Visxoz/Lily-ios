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

    nonisolated struct Item: Equatable, Sendable {
        let link: String
        let title: String
        let subtitle: String
    }

    /// Long enough that a burst of finished downloads is indexed at once
    static let settle = Duration.seconds(10)
    private nonisolated static let batchSize = 500
    private nonisolated static let zeroByte: [UInt8] = [0]

    /// A whole list ready to index
    fileprivate nonisolated struct Listing: Sendable {
        let items: [Item]
        let digest: Data
    }

    /// What a list's index was last given
    fileprivate nonisolated struct Written: Sendable {
        let digest: Data
        let items: [String: Item]
        /// False until this run asks the index what it holds
        let isChecked: Bool
    }

    /// Monotonic stamp so rapid updates coalesce in exact order
    private static var nextSequence: UInt64 = 0

    static func show(_ items: [Item], in list: List) {
        let sequence = nextInOrder()
        Task(priority: .utility) {
            await SpotlightQueue.shared.enqueue(prepare(items), in: list, sequence: sequence)
        }
    }

    fileprivate static func nextInOrder() -> UInt64 {
        nextSequence &+= 1
        return nextSequence
    }

    @concurrent
    fileprivate nonisolated static func prepare(_ tracks: [Track]) async -> Listing {
        await prepare(tracks.map { Item(link: $0.link, title: $0.title, subtitle: $0.byline) })
    }

    /// Sorts and hashes off the main actor so unchanged updates are skipped before touching CoreSpotlight
    @concurrent
    private nonisolated static func prepare(_ raw: [Item]) async -> Listing {
        // Sorted, as downloads come from a dictionary whose order changes every launch
        let items = raw.sorted { $0.link < $1.link }
        var hash = SHA256()
        // Differs from 1.1.0's, whose indexes lost items, so each is checked once
        hash.update(data: zeroByte)
        for item in items {
            feed(item.link, into: &hash)
            feed(item.title, into: &hash)
            feed(item.subtitle, into: &hash)
        }
        return Listing(items: items, digest: Data(hash.finalize()))
    }

    /// Written only when it differs from last time, the digest kept as the index's own state so a system reset reindexes
    @concurrent
    fileprivate nonisolated static func update(_ list: List, to listing: Listing, from last: Written?) async -> Written? {
        guard CSSearchableIndex.isIndexingAvailable() else { return nil }
        let index = CSSearchableIndex(name: list.rawValue)
        let state = try? await index.fetchLastClientState()
        let items = Dictionary(listing.items.map { ($0.link, $0) }, uniquingKeysWith: { _, latest in latest })
        if state == listing.digest { return Written(digest: listing.digest, items: items, isChecked: false) }
        let last = last?.digest == state ? last : nil
        var held: [String: Item]? = items.isEmpty ? [:] : last?.isChecked == true ? last?.items : nil
        // Asked of the index at a run's first change, which puts back anything it lost
        if held == nil {
            held = try? await found(in: list)
            // Nothing, though it was written to before, may be a bad answer, so the next change asks again.
            // A new index has an empty state, not nil.
            if held?.isEmpty == true, state?.isEmpty == false, last?.items.isEmpty != true { held = nil }
        }
        let changed = items.values.filter { held?[$0.link] != $0 }
        // An answer can lack some, so what the index was given counts too
        let gone = Set((held ?? [:]).keys).union((last?.items ?? [:]).keys).subtracting(items.keys)
        // An emptied list goes whole, so signing out leaves none of the last account's playlists
        queueBatch(changed, removing: items.isEmpty ? nil : Array(gone), in: list, on: index)
        // Without the new digest, the next change or launch tries the whole list again
        let digest = held == nil ? Data(zeroByte) : listing.digest
        do {
            try await index.endBatch(withClientState: digest)
            return Written(digest: digest, items: items, isChecked: held != nil)
        } catch {
            return nil
        }
    }

    private nonisolated static func found(in list: List) async throws -> [String: Item] {
        let context = CSSearchQueryContext()
        context.fetchAttributes = ["title", "contentDescription"]
        var found: [String: Item] = [:]
        for try await result in CSSearchQuery(queryString: "domainIdentifier == '\(list.rawValue)'", queryContext: context).results {
            let link = result.item.uniqueIdentifier
            let attributes = result.item.attributeSet
            found[link] = Item(link: link, title: attributes.title ?? "", subtitle: attributes.contentDescription ?? "")
        }
        return found
    }

    private nonisolated static func feed(_ text: String, into hash: inout SHA256) {
        var copy = text
        copy.withUTF8 { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        hash.update(data: zeroByte)
    }

    /// Kept synchronous as awaiting inside an open batch could wait on the batch's own end, and the end reports for the lot.
    /// Never removes the whole list to add it again, as Spotlight then loses most of it.
    private nonisolated static func queueBatch(_ items: [Item], removing gone: [String]?, in list: List, on index: CSSearchableIndex) {
        let type: UTType = list == .playlists ? .playlist : .audio
        index.beginBatch()
        if let gone {
            index.deleteSearchableItems(withIdentifiers: gone, completionHandler: nil)
        } else {
            index.deleteSearchableItems(withDomainIdentifiers: [list.rawValue], completionHandler: nil)
        }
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
        var lastDigest: Data?
        for await tracks in Observations({ downloads.downloadedTracks }) {
            guard let tracks else { continue }
            let listing = await Spotlight.prepare(tracks)
            guard listing.digest != lastDigest else { continue }
            lastDigest = listing.digest
            await SpotlightQueue.shared.enqueue(listing, in: .downloads, sequence: Spotlight.nextInOrder())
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
    private var pending: [Spotlight.List: Spotlight.Listing] = [:]
    private var running: Set<Spotlight.List> = []
    /// What each index was last given, none after a failed batch. Repeats of it avoid XPC round-trips.
    private var written: [Spotlight.List: Spotlight.Written] = [:]

    func enqueue(_ listing: Spotlight.Listing, in list: Spotlight.List, sequence: UInt64) {
        if let latest = latestSequence[list], sequence < latest { return }
        latestSequence[list] = sequence
        pending[list] = listing
        guard running.insert(list).inserted else { return }
        Task(priority: .utility) {
            await self.drain(list)
        }
    }

    private func drain(_ list: Spotlight.List) async {
        while let listing = pending.removeValue(forKey: list) {
            if written[list]?.digest == listing.digest { continue }
            written[list] = await Spotlight.update(list, to: listing, from: written[list])
        }
        running.remove(list)
    }
}
