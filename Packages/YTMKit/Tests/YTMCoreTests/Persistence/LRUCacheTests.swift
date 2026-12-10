import Foundation
import Testing
@testable import YTMCore

@Suite struct LRUCacheTests {
    @Test func evictsLeastRecentlyUsedReturnsEvictedAndSupportsOptionalValues() {
        var cache = LRUCache<String, String?>(limit: 2)
        #expect(cache.isEmpty && cache.count == 0 && cache.keys.isEmpty)
        #expect(cache.value(for: "a") == nil && cache.peek("a") == nil)

        #expect(cache.set(nil, for: "a").isEmpty)
        #expect(cache.set("v2", for: "b").isEmpty)
        #expect(cache.keys == ["a", "b"])

        // peek reads without changing LRU order
        let peeked = cache.peek("a")
        #expect(peeked != nil && peeked == .some(nil))
        #expect(cache.keys == ["a", "b"])

        // value(for:) promotes a past b
        let hit = cache.value(for: "a")
        #expect(hit != nil && hit == .some(nil))
        #expect(cache.keys == ["b", "a"])

        let evicted = cache.set("v3", for: "c")
        #expect(evicted.count == 1 && evicted[0].0 == "b" && evicted[0].1 == "v2")
        #expect(cache.count == 2 && cache.keys == ["a", "c"])
        #expect(cache.remove("a") == .some(nil))
        #expect(cache.remove("missing") == nil)
        #expect(cache.count == 1 && !cache.isEmpty)

        cache.removeAll()
        #expect(cache.isEmpty && cache.keys.isEmpty)
    }

    @Test func removesMatchingAndEvictsOldestWhilePredicateHolds() {
        var cache = LRUCache<String, Int>(limit: 5)
        for (key, value) in [("a", 1), ("b", 2), ("c", 10), ("d", 3), ("e", 20)] {
            cache.set(value, for: key)
        }
        // evict(while:) drops from oldest and stops at the first survivor ("c")
        cache.evict { _, value in value < 5 }
        #expect(cache.keys == ["c", "d", "e"])

        // removeAll(where:) scans all entries while preserving LRU order of survivors
        cache.removeAll { _, value in value < 15 }
        #expect(cache.keys == ["e"] && cache.peek("e") == 20)

        var clamped = LRUCache<String, Int>(limit: 0)
        #expect(clamped.limit == 1)
        clamped.set(1, for: "x")
        let dropped = clamped.set(2, for: "y")
        #expect(dropped.map(\.0) == ["x"] && clamped.keys == ["y"])

        var negative = LRUCache<String, Int>(limit: -5)
        #expect(negative.limit == 1)
        negative.set(10, for: "k1")
        #expect(negative.set(20, for: "k1").isEmpty && negative.peek("k1") == 20)
        #expect(negative.set(30, for: "k2").map(\.0) == ["k1"] && negative.keys == ["k2"])
    }

    @Test func reusesFreedSlotsAndHandlesHeadMiddleTailMutations() {
        var cache = LRUCache<Int, Int>(limit: 4)
        for i in 0..<200 {
            let evicted = cache.set(i * 10, for: i)
            if i < 4 {
                #expect(evicted.isEmpty)
            } else {
                #expect(evicted.count == 1 && evicted[0].0 == i - 4 && evicted[0].1 == (i - 4) * 10)
            }
        }
        #expect(cache.keys == [196, 197, 198, 199])
        #expect(cache.slotCount <= cache.limit, "evicted slots are recycled without growing storage")

        // Updating an existing key at head, middle, and tail promotes it without evicting
        #expect(cache.set(1, for: 196).isEmpty && cache.keys == [197, 198, 199, 196])
        #expect(cache.set(2, for: 198).isEmpty && cache.keys == [197, 199, 196, 198])
        #expect(cache.set(3, for: 198).isEmpty && cache.keys == [197, 199, 196, 198])
        #expect(cache.peek(198) == 3)

        // Remove middle, head, tail, and last remaining node
        #expect(cache.remove(199) == 1990 && cache.keys == [197, 196, 198])
        #expect(cache.remove(197) == 1970 && cache.keys == [196, 198])
        #expect(cache.remove(198) == 3 && cache.keys == [196])
        #expect(cache.remove(196) == 1 && cache.isEmpty && cache.keys.isEmpty)

        // Reinserting after full drain reuses freed slots cleanly
        for i in 1...4 { cache.set(i, for: i) }
        #expect(cache.keys == [1, 2, 3, 4] && cache.slotCount <= cache.limit)

        // evict(while:) draining every item leaves the list reusable
        cache.evict { _, _ in true }
        #expect(cache.isEmpty && cache.keys.isEmpty)
        cache.set(99, for: 9)
        #expect(cache.keys == [9] && cache.value(for: 9) == 99 && cache.slotCount <= cache.limit)

        // removeAll(where:) removing head and tail preserves middle order
        cache.set(100, for: 10)
        cache.set(101, for: 11)
        cache.set(102, for: 12)
        cache.removeAll { key, _ in key == 9 || key == 12 }
        #expect(cache.keys == [10, 11] && cache.count == 2)

        // Optional nil values survive update and eviction cleanly
        var optionalCache = LRUCache<String, Int?>(limit: 2)
        optionalCache.set(nil, for: "a")
        optionalCache.set(5, for: "b")
        optionalCache.set(nil, for: "b")
        #expect(optionalCache.peek("b") == .some(nil))
        let droppedNil = optionalCache.set(7, for: "c")
        #expect(droppedNil.count == 1 && droppedNil[0].0 == "a" && droppedNil[0].1 == nil)
        #expect(optionalCache.keys == ["b", "c"])
    }

    @Test func fileStoreReportsModifiedAtAndTrimsOldestFiles() throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-filestore-helpers-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        #expect(store.modifiedAt(.searches) == nil)
        store.save(["hello"], to: .searches)
        #expect(store.modifiedAt(.searches) != nil)
        store.remove(.searches)
        #expect(store.modifiedAt(.searches) == nil)

        let folder = directory.appending(path: "trim", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (0..<4).map { folder.appending(path: "f\($0).dat", directoryHint: .notDirectory) }
        for (index, file) in files.enumerated() {
            try Data([UInt8(index)]).write(to: file)
            #expect(file.touch(at: Date(timeIntervalSince1970: Double(1_000 + index * 10))))
        }
        // Touching f0 moves it past f1 and f2
        #expect(files[0].touch(at: Date(timeIntervalSince1970: 2_000)))
        FileStore.trimDirectory(folder, keeping: 2)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted()
        #expect(remaining == ["f0.dat", "f3.dat"])
    }
}
