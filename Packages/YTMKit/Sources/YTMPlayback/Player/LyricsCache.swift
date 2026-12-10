import Foundation
import os
import YTMCore

/// Bounded disk LRU cache for streamed lyrics in `Caches/lyrics/`, honouring each song's pick
actor LyricsCache {
    static let limit = 500
    /// Hits stay fresh for 30 days, misses for 7 days so newly added lyrics are picked up
    static let hitTTL: TimeInterval = 30 * 24 * 60 * 60
    static let missTTL: TimeInterval = 7 * 24 * 60 * 60
    /// Tolerates minor clock drift without keeping far-future timestamps forever
    private static let futureSkew: TimeInterval = 3600

    struct Entry: Codable, Sendable {
        let lyrics: Lyrics?
        /// Source and reported-wrong sites at fetch time, timing aside
        let picked: LyricsPick
        let saved: Date
        /// False when fetched for Lock Screen alone without checking word-synced sites
        let wordsChecked: Bool

        init(lyrics: Lyrics?, picked: LyricsPick, saved: Date, wordsChecked: Bool = true) {
            self.lyrics = lyrics
            self.picked = picked
            self.saved = saved
            self.wordsChecked = wordsChecked
        }

        /// Older cache entries lacked `wordsChecked`, treating them as already checked
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            lyrics = try container.decodeIfPresent(Lyrics.self, forKey: .lyrics)
            picked = try container.decode(LyricsPick.self, forKey: .picked)
            saved = try container.decode(Date.self, forKey: .saved)
            wordsChecked = try container.decodeIfPresent(Bool.self, forKey: .wordsChecked) ?? true
        }
    }

    private let directory: URL
    private let maxEntries: Int
    /// Highest accepted mutation generation per song, stopping out-of-order tasks clobbering newer ones
    private var generations: [String: UInt64] = [:]
    /// Cached file count so overwrites and inserts under `maxEntries` skip scanning the directory
    private var knownCount: Int?

    init(directory: URL, limit: Int = LyricsCache.limit) {
        self.directory = directory
        maxEntries = limit
    }

    /// Nil on miss, expired entry, changed pick or an entry needing a word-sync upgrade
    func readEntry(_ id: String, picked: LyricsPick, wordsPreferred: Bool = true, now: Date = .now) -> Entry? {
        guard let url = file(id), let data = try? Data(contentsOf: url) else { return nil }
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data) else {
            deleteFile(url)
            return nil
        }
        guard Self.isFresh(entry, now: now) else {
            deleteFile(url)
            return nil
        }
        guard entry.picked == picked.untimed else { return nil }
        if wordsPreferred, !entry.wordsChecked, entry.lyrics?.isWordSynced != true { return nil }
        // Touch mtime so LRU trimming keeps recently read songs
        url.touch(at: now)
        return entry
    }

    /// Nil on miss, expired entry or changed pick, `.some(nil)` for a fresh confirmed miss
    func read(_ id: String, picked: LyricsPick, wordsPreferred: Bool = true, now: Date = .now) -> Lyrics?? {
        readEntry(id, picked: picked, wordsPreferred: wordsPreferred, now: now).map(\.lyrics)
    }

    /// Writes `lyrics` (or a confirmed miss when `nil`) and trims the oldest files past `maxEntries`
    func save(
        _ lyrics: Lyrics?, for id: String, picked: LyricsPick, wordsChecked: Bool = true,
        generation: UInt64 = 0, now: Date = .now
    ) {
        guard accepts(generation: generation, for: id), let url = file(id) else { return }
        let existed = FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        let entry = Entry(lyrics: lyrics, picked: picked.untimed, saved: now, wordsChecked: wordsChecked)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        guard url.save(data, log: .playback) else { return }
        url.touch(at: now)
        guard !existed else { return }
        if let count = knownCount {
            knownCount = count + 1
        } else {
            knownCount = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).count) ?? 1
        }
        if let count = knownCount, count > maxEntries {
            FileStore.trimDirectory(directory, keeping: maxEntries)
            knownCount = max(0, maxEntries)
        }
    }

    /// Drops `id` from disk, as when the user repicks a source or reports wrong lyrics
    func remove(_ id: String, generation: UInt64 = 0) {
        guard accepts(generation: generation, for: id), let url = file(id) else { return }
        deleteFile(url)
    }

    private func accepts(generation: UInt64, for id: String) -> Bool {
        guard generation > 0 else { return true }
        if let latest = generations[id], generation <= latest { return false }
        generations[id] = generation
        return true
    }

    private func deleteFile(_ url: URL) {
        if (try? FileManager.default.removeItem(at: url)) != nil, let count = knownCount {
            knownCount = max(0, count - 1)
        }
    }

    private func file(_ id: String) -> URL? {
        guard !id.isEmpty, id.isYouTubeIDText else { return nil }
        return directory.appending(path: id, directoryHint: .notDirectory)
    }

    static func isFresh(_ entry: Entry, now: Date) -> Bool {
        let age = now.timeIntervalSince(entry.saved)
        let ttl = entry.lyrics == nil ? missTTL : hitTTL
        return age >= -futureSkew && age < ttl
    }
}
