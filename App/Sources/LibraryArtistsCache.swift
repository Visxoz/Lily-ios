import Foundation
import os
import Synchronization
import YTMCore

/// Caches the signed-in account's library artists on disk, serialised so account switches never race saves
nonisolated final class LibraryArtistsCache: Sendable {
    static let shared = LibraryArtistsCache()

    private struct Entry: Codable, Sendable {
        let fetchedAt: Date
        let artists: LibraryArtists
    }

    private static let ttl: TimeInterval = 24 * 60 * 60
    private static let log = Logger(subsystem: "Lily", category: "LibraryArtists")

    private let file: URL
    private let queue = DispatchQueue(label: "Lily.LibraryArtists", qos: .utility)
    private let latest = Mutex<UInt64>(0)

    init(file: URL = URL.cachesDirectory.appending(path: "library-artists.json")) {
        self.file = file
    }

    /// Reads the cached artists after queued writes and clears, returning nil when absent or expired
    @concurrent
    func load() async -> LibraryArtists? {
        let file = file
        let data = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            queue.async {
                continuation.resume(returning: try? Data(contentsOf: file))
            }
        }
        guard let data, let saved = try? JSONDecoder().decode(Entry.self, from: data) else { return nil }
        let age = Date.now.timeIntervalSince(saved.fetchedAt)
        return age >= 0 && age < Self.ttl ? saved.artists : nil
    }

    /// Writes atomically on the serial queue, skipped if overtaken by a newer save or clear
    func save(_ artists: LibraryArtists) {
        let ticket = nextTicket()
        let file = file
        queue.async { [self] in
            guard isLatest(ticket) else { return }
            do {
                let data = try JSONEncoder().encode(Entry(fetchedAt: .now, artists: artists))
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
            } catch {
                Self.log.error("library-artists.json could not be saved: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Cancels queued saves and removes the cached file on the serial queue
    func clear() {
        _ = nextTicket()
        let file = file
        queue.async {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func nextTicket() -> UInt64 {
        latest.withLock { value in
            value &+= 1
            return value
        }
    }

    private func isLatest(_ ticket: UInt64) -> Bool {
        latest.withLock { $0 == ticket }
    }
}
