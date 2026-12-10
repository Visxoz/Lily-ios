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
    package var isEmpty: Bool { index.isEmpty }
    var slotCount: Int { nodes.count }

    /// Oldest key first, most recently used key last
    package var keys: [Key] {
        var result: [Key] = []
        result.reserveCapacity(index.count)
        var cursor = head
        while let slot = cursor {
            if let entry = nodes[slot].entry { result.append(entry.key) }
            cursor = nodes[slot].next
        }
        return result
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

    @discardableResult
    package mutating func set(_ value: Value, for key: Key) -> [(Key, Value)] {
        if let slot = index[key] {
            nodes[slot].entry?.value = value
            moveToTail(slot)
            return []
        }
        var evicted: [(Key, Value)] = []
        // Evict before allocating so recycled slots keep `nodes` bounded by `limit`
        while index.count >= limit, let oldest = head {
            if let removed = release(oldest) {
                evicted.append(removed)
            }
        }
        let slot = allocate(key: key, value: value)
        index[key] = slot
        appendTail(slot)
        return evicted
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

    /// Drops entries from oldest while `predicate` holds, stopping at the first survivor
    package mutating func evict(while predicate: (Key, Value) -> Bool) {
        while let oldest = head, let entry = nodes[oldest].entry, predicate(entry.key, entry.value) {
            _ = release(oldest)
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
