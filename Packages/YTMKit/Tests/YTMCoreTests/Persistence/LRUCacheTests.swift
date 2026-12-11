import Foundation
import Testing
@testable import YTMCore

@Suite struct LRUCacheTests {
    @Test func evictsLeastRecentlyUsedAndSupportsOptionalValues() {
        var cache = LRUCache<String, String?>(limit: 2)
        #expect(cache.count == 0 && cache.keys.isEmpty && cache.oldestKey == nil)
        #expect(cache.value(for: "a") == nil && cache.peek("a") == nil)

        cache.set(nil, for: "a")
        cache.set("v2", for: "b")
        #expect(cache.keys == ["a", "b"] && cache.oldestKey == "a")

        // peek reads without changing LRU order
        let peeked = cache.peek("a")
        #expect(peeked != nil && peeked == .some(nil))
        #expect(cache.keys == ["a", "b"])

        // value(for:) promotes a past b
        let hit = cache.value(for: "a")
        #expect(hit != nil && hit == .some(nil))
        #expect(cache.keys == ["b", "a"] && cache.oldestKey == "b")

        cache.set("v3", for: "c")
        #expect(cache.peek("b") == nil)
        #expect(cache.count == 2 && cache.keys == ["a", "c"])
        #expect(cache.remove("a") == .some(nil))
        #expect(cache.remove("missing") == nil)
        #expect(cache.count == 1 && cache.oldestKey == "c")

        cache.removeAll()
        #expect(cache.count == 0 && cache.keys.isEmpty && cache.oldestKey == nil)
    }

    @Test func removesMatchingAndClampsItsLimit() {
        var cache = LRUCache<String, Int>(limit: 5)
        for (key, value) in [("a", 1), ("b", 2), ("c", 10), ("d", 3), ("e", 20)] {
            cache.set(value, for: key)
        }
        // removeAll(where:) scans all entries while preserving LRU order of survivors
        cache.removeAll { _, value in value < 5 }
        #expect(cache.keys == ["c", "e"])
        cache.removeAll { _, value in value < 15 }
        #expect(cache.keys == ["e"] && cache.peek("e") == 20)

        // A full cache drops stale entries before the least recently used live one
        var timed = LRUCache<String, Int>(limit: 2)
        timed.set(5, for: "live")
        timed.set(1, for: "stale")
        timed.set(6, for: "new") { $0 < 3 }
        #expect(timed.keys == ["live", "new"])

        var clamped = LRUCache<String, Int>(limit: 0)
        #expect(clamped.limit == 1)
        clamped.set(1, for: "x")
        clamped.set(2, for: "y")
        #expect(clamped.keys == ["y"])

        var negative = LRUCache<String, Int>(limit: -5)
        #expect(negative.limit == 1)
        negative.set(10, for: "k1")
        negative.set(20, for: "k1")
        #expect(negative.peek("k1") == 20)
        negative.set(30, for: "k2")
        #expect(negative.keys == ["k2"])
    }

    @Test func reusesFreedSlotsAndHandlesHeadMiddleTailMutations() {
        var cache = LRUCache<Int, Int>(limit: 4)
        for i in 0..<200 {
            cache.set(i * 10, for: i)
            #expect(cache.count == min(i + 1, 4) && cache.oldestKey == max(0, i - 3))
        }
        #expect(cache.keys == [196, 197, 198, 199])

        // Updating an existing key at head, middle, and tail promotes it without evicting
        cache.set(1, for: 196)
        #expect(cache.keys == [197, 198, 199, 196])
        cache.set(2, for: 198)
        #expect(cache.keys == [197, 199, 196, 198])
        cache.set(3, for: 198)
        #expect(cache.keys == [197, 199, 196, 198])
        #expect(cache.peek(198) == 3)

        // Remove middle, head, tail, and last remaining node
        #expect(cache.remove(199) == 1990 && cache.keys == [197, 196, 198])
        #expect(cache.remove(197) == 1970 && cache.keys == [196, 198])
        #expect(cache.remove(198) == 3 && cache.keys == [196])
        #expect(cache.remove(196) == 1 && cache.count == 0 && cache.keys.isEmpty)

        // Reinserting after full drain reuses freed slots cleanly
        for i in 1...4 { cache.set(i, for: i) }
        #expect(cache.keys == [1, 2, 3, 4])

        // Draining from the oldest leaves the list reusable
        while let oldest = cache.oldestKey { cache.remove(oldest) }
        #expect(cache.count == 0 && cache.keys.isEmpty)
        cache.set(99, for: 9)
        #expect(cache.keys == [9] && cache.value(for: 9) == 99)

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
        optionalCache.set(7, for: "c")
        #expect(optionalCache.peek("a") == nil && optionalCache.keys == ["b", "c"])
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
