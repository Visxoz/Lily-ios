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
    /// Bumped whenever `singles`, `collections` or `smart` changes, so `songs` edits skip deep equality
    var wantedGeneration: UInt64 = Self.nextGeneration()

    private enum CodingKeys: String, CodingKey {
        case songs, singles, collections, smart, collectionsSynced, smartRefreshed
    }

    private static func nextGeneration() -> UInt64 {
        nextWantedGeneration.wrappingAdd(1, ordering: .relaxed).newValue
    }

    /// Each song once, in download order, singles, then collections', then smart picks.
    var wanted: [Track] { wantedState().wanted }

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

struct DownloadedSong: Codable, Sendable {
    var track: Track
    /// Saved without headers. Its URL is rebuilt from `key`, as the app's container moves with updates.
    var stream: ResolvedStream
    var added: Date

    var key: String { Self.key(videoId: track.id, itag: stream.itag) }

    /// The file's name, shared with the play cache so a song played lately is adopted rather than fetched.
    static func key(videoId: String, itag: Int) -> String { "\(videoId)-\(itag)" }
}

/// An album or playlist, kept in step with YouTube's once a day.
struct DownloadedCollection: Codable, Equatable, Sendable {
    var route: Route
    var title: String
    var subtitle: String
    var thumbnail: String?
    var tracks: [Track]

    /// Nil for any other route, which is never downloaded.
    var card: Card? {
        switch route {
        case .album(let id): Card(kind: .album, id: id, title: title, subtitle: subtitle, thumbnail: thumbnail)
        case .playlist(let id): Card(kind: .playlist, id: id, title: title, subtitle: subtitle, thumbnail: thumbnail)
        default: nil
        }
    }
}
