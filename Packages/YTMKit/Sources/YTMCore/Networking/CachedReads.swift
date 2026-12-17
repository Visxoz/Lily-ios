import Foundation
import Synchronization

/// A small cache of parsed answers, shared until the last reader leaves
final class CachedReads<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct Entry: Sendable {
        let value: Value
        let expiry: ContinuousClock.Instant?
    }

    private let entries: Mutex<LRUCache<Key, Entry>>
    private let pending = Joined<Key, Value>()
    private let lifetime: Duration?

    init(limit: Int, lifetime: Duration? = nil) {
        entries = Mutex(LRUCache(limit: limit))
        self.lifetime = lifetime
    }

    func cached(_ key: Key, now: ContinuousClock.Instant = .now) -> Value? {
        entries.withLock { entries in
            guard let entry = entries.value(for: key) else { return nil }
            if let expiry = entry.expiry, now >= expiry {
                entries.remove(key)
                return nil
            }
            return entry.value
        }
    }

    func store(_ value: Value, for key: Key, now: ContinuousClock.Instant = .now) {
        let entry = Entry(value: value, expiry: lifetime.map { now + $0 })
        entries.withLock { $0.set(entry, for: key) }
    }

    func value(
        for key: Key, reload: Bool = false, keep: @escaping @Sendable (Value) -> Bool = { _ in true },
        fetch: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        if !reload, let hit = cached(key) { return hit }
        return try await pending.value(for: key) { [self] in
            // Another reader may have finished on our way to the actor
            if !reload, let hit = cached(key) { return hit }
            let value = try await fetch()
            try Task.checkCancellation()
            if keep(value) {
                store(value, for: key)
            } else if reload {
                // A fresh empty answer still replaces the old one
                _ = entries.withLock { $0.remove(key) }
            }
            return value
        }
    }
}
