import Foundation

/// The songs played on this phone, newest first, one entry per song.
public struct PlayHistory: Codable, Sendable {
    static let limit = 500
    // Plays only move songs to the front. After a few of them it's cheaper to start a fresh file.
    private static let batchSize = 24
    private(set) var batch = UUID()
    private var recent = 0

    public private(set) var tracks: [Track]
    /// Songs whose latest play has not yet counted.
    public private(set) var skipped: Set<String>

    /// Keeps the newest play of each song, up to the limit.
    public init(tracks: [Track] = [], skipped: Set<String> = []) {
        var seen = Set<String>()
        self.tracks = []
        for track in tracks where seen.insert(track.id).inserted {
            self.tracks.append(track)
            if self.tracks.count == Self.limit { break }
        }
        self.skipped = skipped.intersection(seen)
    }

    private enum CodingKeys: String, CodingKey { case tracks, skipped }

    /// The same layout as history.json, with a stamp tying the latest plays to their full list.
    struct Saved: Codable, Sendable {
        let batch: UUID?
        let tracks: [Track]
        let skipped: Set<String>?

        init(_ history: PlayHistory, whole: Bool) {
            batch = history.batch
            tracks = whole ? history.tracks : Array(history.tracks.prefix(history.recent))
            skipped = history.skipped
        }

        init(from decoder: any Decoder) throws {
            let file = try decoder.container(keyedBy: CodingKeys.self)
            batch = try? file.decode(UUID.self, forKey: .batch)
            tracks = try file.decode([Track].self, forKey: .tracks)
            skipped = try? file.decode(Set<String>.self, forKey: .skipped)
        }
    }

    public init(from decoder: any Decoder) throws {
        let saved = try Saved(from: decoder)
        // A file from before skips were kept counts every play as heard.
        self.init(tracks: saved.tracks, skipped: saved.skipped ?? [])
    }

    /// Those heard long enough to count, newest first.
    public var heard: [Track] {
        tracks.filter { !skipped.contains($0.id) }
    }

    /// Puts `track` first, left out of `heard` until `markHeard`.
    public mutating func record(_ track: Track) {
        if recent == Self.batchSize { restartBatch() }
        recent += 1
        tracks.removeAll { $0.id == track.id }
        tracks.insert(track.unrated, at: 0)
        skipped.insert(track.id)
        trim()
    }

    public mutating func markHeard(_ id: String) {
        skipped.remove(id)
    }

    /// For `putBack`, the skip stays so a play counted meanwhile comes back heard
    public mutating func remove(_ id: String) -> (track: Track, at: Int)? {
        guard let at = tracks.firstIndex(where: { $0.id == id }) else { return nil }
        restartBatch()
        return (tracks.remove(at: at), at)
    }

    /// Unless it has played again since
    public mutating func putBack(_ track: Track, at: Int) {
        guard !tracks.contains(where: { $0.id == track.id }) else { return }
        restartBatch()
        tracks.insert(track, at: min(at, tracks.count))
        trim()
    }

    private mutating func restartBatch() {
        batch = UUID()
        recent = 0
    }

    private mutating func trim() {
        guard tracks.count > Self.limit else { return }
        for dropped in tracks[Self.limit...] { skipped.remove(dropped.id) }
        tracks.removeLast(tracks.count - Self.limit)
    }
}
