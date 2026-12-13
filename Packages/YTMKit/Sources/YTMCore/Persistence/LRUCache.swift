import Foundation

private struct LRUEntry<Key, Value> {
    let key: Key
    var value: Value
}

extension LRUEntry: Sendable where Key: Sendable, Value: Sendable {}

private struct LRUSlot<Key, Value> {
    var entry: LRUEntry<Key, Value>?
    var prev: Int?
    var next: Int?
}

extension LRUSlot: Sendable where Key: Sendable, Value: Sendable {}

/// Bounded least-recently-used map, value-typed so actors and locks hold it without extra synchronisation
package struct LRUCache<Key: Hashable, Value> {
    private typealias Slot = LRUSlot<Key, Value>

    package let limit: Int
    private var nodes: [Slot] = []
    private var index: [Key: Int] = [:]
    /// Oldest entry
    private var head: Int?
    /// Most recently used entry
    private var tail: Int?
    /// Head of the recycled slot free list
    private var freeHead: Int?

    package init(limit: Int) {
        self.limit = max(1, limit)
    }

    package var count: Int { index.count }

    /// The least recently used key, without walking the list
    package var oldestKey: Key? {
        head.flatMap { nodes[$0].entry?.key }
    }

    /// Oldest key first, most recently used key last
    package var keys: [Key] {
        var result: [Key] = []
        result.reserveCapacity(index.count)
        forEach { key, _ in result.append(key) }
        return result
    }

    /// Walks every live entry from oldest to newest without copying keys
    package func forEach(_ body: (Key, Value) -> Void) {
        var cursor = head
        while let slot = cursor {
            if let entry = nodes[slot].entry { body(entry.key, entry.value) }
            cursor = nodes[slot].next
        }
    }

    package mutating func value(for key: Key) -> Value? {
        guard let slot = index[key], let entry = nodes[slot].entry else { return nil }
        moveToTail(slot)
        return entry.value
    }

    package func peek(_ key: Key) -> Value? {
        guard let slot = index[key] else { return nil }
        return nodes[slot].entry?.value
    }

    package mutating func set(_ value: Value, for key: Key) {
        if let slot = index[key] {
            nodes[slot].entry?.value = value
            moveToTail(slot)
            return
        }
        // Evict before allocating so recycled slots keep `nodes` bounded by `limit`
        while index.count >= limit, let oldest = head {
            _ = release(oldest)
        }
        let slot = allocate(key: key, value: value)
        index[key] = slot
        appendTail(slot)
    }

    /// As `set`, first dropping every `stale` entry when a new key finds it full, so eviction spares a live one
    package mutating func set(_ value: Value, for key: Key, purging stale: (Value) -> Bool) {
        if index.count >= limit, index[key] == nil { removeAll { stale($1) } }
        set(value, for: key)
    }

    @discardableResult
    package mutating func remove(_ key: Key) -> Value? {
        guard let slot = index[key] else { return nil }
        return release(slot)?.1
    }

    package mutating func removeAll() {
        nodes.removeAll(keepingCapacity: false)
        index.removeAll(keepingCapacity: false)
        head = nil
        tail = nil
        freeHead = nil
    }

    package mutating func removeAll(where predicate: (Key, Value) -> Bool) {
        var cursor = head
        while let slot = cursor {
            let next = nodes[slot].next
            if let entry = nodes[slot].entry, predicate(entry.key, entry.value) {
                _ = release(slot)
            }
            cursor = next
        }
    }

    private mutating func allocate(key: Key, value: Value) -> Int {
        let fresh = Slot(entry: LRUEntry(key: key, value: value), prev: nil, next: nil)
        if let reused = freeHead {
            freeHead = nodes[reused].next
            nodes[reused] = fresh
            return reused
        }
        let slot = nodes.count
        nodes.append(fresh)
        return slot
    }

    private mutating func moveToTail(_ slot: Int) {
        guard tail != slot else { return }
        unlink(slot)
        appendTail(slot)
    }

    private mutating func unlink(_ slot: Int) {
        let prev = nodes[slot].prev
        let next = nodes[slot].next
        if let prev {
            nodes[prev].next = next
        } else {
            head = next
        }
        if let next {
            nodes[next].prev = prev
        } else {
            tail = prev
        }
        nodes[slot].prev = nil
        nodes[slot].next = nil
    }

    private mutating func appendTail(_ slot: Int) {
        nodes[slot].prev = tail
        nodes[slot].next = nil
        if let oldTail = tail {
            nodes[oldTail].next = slot
        } else {
            head = slot
        }
        tail = slot
    }

    private mutating func release(_ slot: Int) -> (Key, Value)? {
        unlink(slot)
        guard let entry = nodes[slot].entry else { return nil }
        nodes[slot].entry = nil
        nodes[slot].next = freeHead
        freeHead = slot
        index.removeValue(forKey: entry.key)
        return (entry.key, entry.value)
    }
}

extension LRUCache: Sendable where Key: Sendable, Value: Sendable {}
