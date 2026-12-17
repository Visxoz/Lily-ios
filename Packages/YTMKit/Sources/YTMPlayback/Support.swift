import Foundation
import Observation
import os
import Synchronization
import YTMCore

extension Logger {
    /// Never cookies or stream URLs.
    static let playback = Logger(subsystem: "Lily", category: "Playback")
}

/// Folders of songs held on the phone
extension URL {
    /// Made, and left out of backups as the songs can be had again
    func keepOutOfBackups() {
        if (try? resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true { return }
        try? FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
        excludeFromBackups()
    }

    var exists: Bool {
        FileManager.default.fileExists(atPath: path(percentEncoded: false))
    }
}

/// One JSON file kept apart from FileStore, saved in order off the caller's thread, last save winning
final class JSONFileQueue: Sendable {
    /// `@unchecked`, only touched on the owning serial queue
    private final class Coders: @unchecked Sendable {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
    }

    private let queue: DispatchQueue
    /// Latest queued write per file, flushed by the first write or load on `queue` so loads always see prior saves
    private let pending = Mutex<[URL: @Sendable (Coders) -> Void]>([:])
    private let coders = Coders()

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    /// Encoded and written atomically on the queue, nil removing the file, overtaken writes skipped
    func save<Value: Encodable & Sendable>(_ value: Value?, to file: URL) {
        let write: @Sendable (Coders) -> Void = { coders in
            guard let value else {
                try? FileManager.default.removeItem(at: file)
                return
            }
            guard let data = try? coders.encoder.encode(value) else { return }
            file.save(data, log: .playback)
        }
        let shouldSchedule = pending.withLock { map in
            let fresh = map[file] == nil
            map[file] = write
            return fresh
        }
        guard shouldSchedule else { return }
        queue.async { self.flush(file) }
    }

    /// Decoded and read into `Value` on the queue without blocking a cooperative thread, nil when absent or unreadable
    func load<Stored: Decodable & SendableMetatype, Value: Sendable>(_ file: URL, as _: Stored.Type, _ read: @escaping @Sendable (Stored) -> Value) async -> Value? {
        await withCheckedContinuation { done in
            queue.async {
                self.flush(file)
                guard let data = try? Data(contentsOf: file), let decoded = try? self.coders.decoder.decode(Stored.self, from: data) else {
                    done.resume(returning: nil)
                    return
                }
                done.resume(returning: read(decoded))
            }
        }
    }

    private func flush(_ file: URL) {
        guard let write = pending.withLock({ $0.removeValue(forKey: file) }) else { return }
        write(coders)
    }
}

/// Fixed observation buckets keyed by ID, so changing one song redraws almost no others
@MainActor struct StripedObservation {
    @MainActor @Observable final class Slot {
        var revision = 0
    }

    private static let mask: UInt64 = 63
    private let slots: [Slot]

    init() {
        slots = (0..<64).map { _ in Slot() }
    }

    func observe(_ id: String) {
        _ = slots[index(for: id)].revision
    }

    func notify(_ id: String) {
        slots[index(for: id)].revision &+= 1
    }

    func notify(_ first: String?, _ second: String?) {
        let a = first.map(index(for:))
        let b = second.map(index(for:))
        if let a { slots[a].revision &+= 1 }
        if let b, b != a { slots[b].revision &+= 1 }
    }

    func notify(_ ids: some Sequence<String>) {
        var touched: UInt64 = 0
        for id in ids {
            let slot = index(for: id)
            let bit = UInt64(1) << slot
            if touched & bit == 0 {
                touched |= bit
                slots[slot].revision &+= 1
            }
        }
    }

    func notifyAll() {
        for slot in slots { slot.revision &+= 1 }
    }

    private func index(for id: String) -> Int {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in id.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Int(hash & Self.mask)
    }
}

/// Single-flight loader for files that may be locked before first unlock, retrying until a read succeeds
@MainActor final class LockedFileLoader {
    private(set) var loaded = false
    private var loading: Task<Void, Never>?

    isolated deinit {
        loading?.cancel()
    }

    func load<Value: Sendable>(read: @escaping @Sendable () async -> Value?, apply: @escaping @MainActor (Value) -> Void) async {
        guard !loaded else { return }
        if loading == nil {
            loading = Task { [weak self] in
                let result = await read()
                guard let self, !Task.isCancelled else { return }
                loading = nil
                guard let result else { return }
                loaded = true
                apply(result)
            }
        }
        await loading?.value
    }

    /// Drops an in-flight read after a clear or restore, so older disk state never lands over it
    func markLoaded() {
        loading?.cancel()
        loading = nil
        loaded = true
    }
}

extension Result where Failure == any Error {
    /// `init(catching:)` for async work.
    init(_ body: @Sendable () async throws -> Success) async {
        do {
            self = .success(try await body())
        } catch {
            self = .failure(error)
        }
    }
}
