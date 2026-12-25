import Foundation
import Observation
import Synchronization
import YTMCore

public enum DownloadState: Equatable, Sendable {
    case none
    /// Waiting its turn, or for a network downloads may use.
    case waiting
    case downloading(Double)
    case downloaded
    /// An album or playlist whose only missing songs failed, so nothing is on its way until the next retry
    case incomplete
}

/// From 0 to 1. Each song downloading has its own, so a step redraws only the views showing that song.
@MainActor @Observable final class DownloadProgress {
    var fraction: Double = 0
}

/// An album's or playlist's songs that are done, kept until the index or failed songs change.
struct CollectionTally {
    var ids: Set<String>
    var done: Int
    var failed: Int
    var count: Int
}

/// What the Downloads page shows beyond the index and failed songs.
struct PageKey: Equatable {
    var revision: Int
    var canDownload: Bool
    var online: Bool?
    var account: Account?
}

/// Only dates and positions need sorting. Replacing the index invalidates this snapshot and its wanted positions.
struct DownloadListing {
    private(set) var tracks: [Track]
    private(set) var bytes: Int64
    private(set) var missing: [Int]
    private var arrivals: [Track] = []
    private var newest: Date?

    init(_ songs: [String: DownloadedSong], wanted: [Track]) {
        var total: Int64 = 0
        var order = songs.indices.map { position in
            let song = songs[position].value
            total += song.stream.contentLength
            return (position, song.added)
        }
        order.sort { $0.1 > $1.1 }
        tracks = order.map { songs[$0.0].value.track }
        missing = wanted.indices.filter { songs[wanted[$0].id] == nil }
        newest = order.first?.1
        bytes = total
    }

    /// A clock put back or a tie needs the dictionary's full stable ordering again
    mutating func record(_ song: DownloadedSong) -> Bool {
        if let newest, newest >= song.added { return false }
        newest = song.added
        bytes += song.stream.contentLength
        arrivals.append(song.track)
        return true
    }

    /// Several downloads can finish between page reads. Copy the visible list at most once per read.
    mutating func includeArrivals(_ songs: [String: DownloadedSong], wanted: [Track]) {
        guard !arrivals.isEmpty else { return }
        tracks.insert(contentsOf: arrivals.reversed(), at: 0)
        arrivals.removeAll()
        missing.removeAll { songs[wanted[$0].id] != nil }
    }
}

/// What the phone keeps, saved as `downloads.json`.
struct DownloadIndex: Codable, Sendable {
    private static let nextWantedGeneration = Atomic<UInt64>(0)

    /// Downloaded songs by video ID.
    var songs: [String: DownloadedSong] = [:]
    /// Songs downloaded one by one, newest first.
    var singles: [Track] = [] {
        didSet { wantedGeneration = Self.nextGeneration() }
    }
    /// Newest first.
    var collections: [DownloadedCollection] = [] {
        didSet { wantedGeneration = Self.nextGeneration() }
    }
    var smart: [Track] = [] {
        didSet { wantedGeneration = Self.nextGeneration() }
    }
    var collectionsSynced: Date?
    var smartRefreshed: Date?
    /// Set as the file is written, tying the songs finished since to it
    var batch: UUID?
    /// Bumped whenever `singles`, `collections` or `smart` changes, so `songs` edits skip deep equality
    var wantedGeneration: UInt64 = Self.nextGeneration()

    private enum CodingKeys: String, CodingKey {
        case songs, singles, collections, smart, collectionsSynced, smartRefreshed, batch
    }

    private static func nextGeneration() -> UInt64 {
        nextWantedGeneration.wrappingAdd(1, ordering: .relaxed).newValue
    }

    /// Each song once, in download order, singles, then collections', then smart picks.
    /// Single pass building `wanted`, `wantedIDs` and `collected` without intermediate arrays
    func wantedState() -> (wanted: [Track], wantedIDs: Set<String>, collected: Set<String>) {
        let collectionTracks = collections.reduce(0) { $0 + $1.tracks.count }
        let total = singles.count + collectionTracks + smart.count
        var wanted: [Track] = []
        var seen = Set<String>()
        var collected = Set<String>()
        wanted.reserveCapacity(total)
        seen.reserveCapacity(total)
        collected.reserveCapacity(collectionTracks)
        for track in singles where seen.insert(track.id).inserted {
            wanted.append(track)
        }
        for collection in collections {
            for track in collection.tracks {
                collected.insert(track.id)
                if seen.insert(track.id).inserted { wanted.append(track) }
            }
        }
        for track in smart where seen.insert(track.id).inserted {
            wanted.append(track)
        }
        return (wanted, seen, collected)
    }
}

/// Songs finished since the index was last written whole, saved alone as `downloads-recent.json` till the next whole save.
struct RecentDownloads: Codable, Sendable {
    /// Beyond these, writing them again each time costs more than the index afresh
    static let limit = 200

    /// The index's these belong with, any other index leaving them out
    var batch = UUID()
    var songs: [String: DownloadedSong] = [:]
}

struct DownloadedSong: Codable, Sendable {
    var track: Track
    /// Saved without headers. Its URL is rebuilt from `key`, as the app's container moves with updates.
    var stream: ResolvedStream
    var added: Date

    var key: String { Self.key(videoId: track.id, itag: stream.itag) }

    /// The file's name, shared with the play cache so a song played lately is adopted rather than fetched.
    static func key(videoId: String, itag: Int) -> String { "\(videoId)-\(itag)" }
}

/// An album or playlist, kept in step with YouTube's.
struct DownloadedCollection: Codable, Equatable, Sendable {
    var route: Route
    var title: String
    var subtitle: String
    var thumbnail: String?
    var tracks: [Track]
    /// YouTube's as `tracks` loaded, nil once edited here
    var stamp: PlaylistStamp?
    /// Whose list a per-account route is, nil in older files, which the next account to sync takes over
    var owner: Account?
    /// Songs in `tracks` that YouTube counts but doesn't list, as with ones it greys out
    var kept: [String]?
    /// How many songs YouTube counted but didn't list at the last whole load, on the phone or not
    var unlisted: Int?

    /// Nil for any other route, which is never downloaded.
    var card: Card? {
        switch route {
        case .album(let id): Card(kind: .album, id: id, title: title, subtitle: subtitle, thumbnail: thumbnail)
        case .playlist(let id): Card(kind: .playlist, id: id, title: title, subtitle: subtitle, thumbnail: thumbnail)
        default: nil
        }
    }

    /// Never signed out, when nothing says whose is wanted
    func isAnother(than account: Account?) -> Bool {
        owner != nil && account != nil && !Settings.same(owner, account)
    }

    func syncs(for account: Account?) -> Bool {
        !route.isPerAccount || account != nil && !isAnother(than: account)
    }

    /// Takes YouTube's list, keeping songs on the phone that it still counts but no longer lists. One really removed
    /// leaves the count as well, so it goes. A list that isn't `whole` can't say what was removed, so it only adds
    mutating func sync(_ answer: [Track], whole: Bool = true, stamp: PlaylistStamp?, songs: [String: DownloadedSong]) {
        let (listed, before) = (Set(answer.map(\.id)), Set(kept ?? []))
        guard whole else {
            tracks = answer + tracks.filter { !listed.contains($0.id) }
            self.stamp = stamp
            return
        }
        let missing = tracks.filter { !listed.contains($0.id) && songs[$0.id] != nil }
        let old = missing.filter { before.contains($0.id) }
        let new = missing.filter { !before.contains($0.id) }
        let out = stamp?.count.map { max($0 - answer.count, 0) } ?? old.count
        // Those already unlisted last time say nothing of a song that has only just gone, nor does a first load. A kept
        // one listed again no longer counts among them
        let known = (unlisted ?? out) - (before.count - old.count)
        let stay = old.prefix(out) + new.prefix(max(out - max(old.count, known), 0))
        tracks = answer + stay
        kept = stay.isEmpty ? nil : stay.map(\.id)
        if stamp?.count != nil { unlisted = out }
        self.stamp = stamp
    }
}
