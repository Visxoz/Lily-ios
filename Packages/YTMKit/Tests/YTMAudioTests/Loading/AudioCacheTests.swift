import Foundation
import Testing
@testable import YTMAudio

struct AudioCacheTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func store(_ key: String, bytes: Int, age: TimeInterval, in cache: AudioCache) throws {
        let part = try cache.makePart(for: key)
        try Data(count: bytes).write(to: part)
        cache.commit(part, as: key)
        let file = try #require(cache.completeFile(for: key, length: Int64(bytes)))
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-age)], ofItemAtPath: file.path)
    }

    @Test func evictsTheLeastRecentlyPlayedPastItsCap() throws {
        let cache = AudioCache(.init(directory: directory, limit: 25))
        try store("old", bytes: 10, age: 300, in: cache)
        try store("older", bytes: 10, age: 600, in: cache)
        // Playing it marks it as just used, so the other goes first.
        #expect(cache.completeFile(for: "older", length: 10) != nil)
        try store("new", bytes: 10, age: 0, in: cache)
        #expect(cache.completeFile(for: "old", length: 10) == nil)
        #expect(cache.completeFile(for: "older", length: 10) != nil)
        #expect(cache.size() == 20)
    }

    @Test func losslessCopiesKeepToHalfTheCapAndGoWhenAsked() throws {
        let cache = AudioCache(.init(directory: directory, limit: 100))
        try store("a-251", bytes: 30, age: 0, in: cache)
        try store("b-90000", bytes: 30, age: 0, in: cache)
        try store("c-90000", bytes: 30, age: 0, in: cache)
        #expect(cache.completeFile(for: "b-90000", length: 30) == nil, "two would pass half the cap")
        #expect(cache.completeFile(for: "a-251", length: 30) != nil, "YouTube's copy stays")
        #expect(cache.completeFile(for: "c-90000", length: 30) != nil)
        let part = try cache.makePart(for: "big-90000")
        try Data(count: 60).write(to: part)
        #expect(!cache.commit(part, as: "big-90000"))
        #expect(cache.completeFile(for: "big-90000", length: 60) == nil, "over the whole share, played but not kept")
        cache.removeLossless()
        #expect(cache.completeFile(for: "c-90000", length: 30) == nil)
        #expect(cache.size() == 30)
    }

    @Test func keepsTheFileJustCommittedThoughItIsPastTheCap() throws {
        let cache = AudioCache(.init(directory: directory, limit: 15))
        try store("mix", bytes: 20, age: 0, in: cache)
        #expect(cache.completeFile(for: "mix", length: 20) != nil, "spared though past the cap")
    }

    @Test func keepsAFileBeingReadThoughItIsPastTheCap() throws {
        let cache = AudioCache(.init(directory: directory, limit: 15))
        cache.hold("mix")
        try store("mix", bytes: 20, age: 600, in: cache)
        try store("song", bytes: 10, age: 0, in: cache)
        #expect(cache.completeFile(for: "mix", length: 20) != nil, "not evicted by the next commit")
        cache.release("mix")
        try store("other", bytes: 10, age: 0, in: cache)
        #expect(cache.completeFile(for: "mix", length: 20) == nil, "read no more, the cap holds again")
        #expect(cache.size() <= 15)
    }

    @Test func takesOnlyCompleteFilesOfTheRightLength() throws {
        let cache = AudioCache(.init(directory: directory, limit: 1 << 20))
        let part = try cache.makePart(for: "song-251")
        try Data(count: 64).write(to: part)
        #expect(cache.size() == 0, "a part is not in the cache yet")
        #expect(cache.completeFile(for: "song-251", length: 64) == nil)
        cache.commit(part, as: "song-251")
        #expect(cache.completeFile(for: "song-251", length: 64) != nil)
        #expect(cache.completeFile(for: "song-251", length: 65) == nil, "another encode")
        #expect(cache.completeFile(for: "song-251", length: 0) != nil, "a length the server did not give")
        cache.clear()
        #expect(cache.size() == 0)
    }

    @Test func removesPartsLeftByAnEarlierRun() throws {
        let part = try AudioCache(.init(directory: directory, limit: 1 << 20)).makePart(for: "cut-short")
        _ = AudioCache(.init(directory: directory, limit: 1 << 20))
        #expect(!FileManager.default.fileExists(atPath: part.path))
    }

    @Test func trimsToASmallerCapAtLaunch() throws {
        let cache = AudioCache(.init(directory: directory, limit: 1 << 20))
        try store("old", bytes: 10, age: 300, in: cache)
        try store("new", bytes: 10, age: 0, in: cache)
        let smaller = AudioCache(.init(directory: directory, limit: 15))
        #expect(smaller.completeFile(for: "old", length: 10) == nil)
        #expect(smaller.completeFile(for: "new", length: 10) != nil)
    }

    @Test func trimsAtOnceToALowerCap() throws {
        let cache = AudioCache(.init(directory: directory, limit: .max))
        try store("old", bytes: 10, age: 300, in: cache)
        try store("new", bytes: 10, age: 0, in: cache)
        #expect(cache.size() == 20, "unbounded, nothing goes")
        cache.setLimit(15)
        #expect(cache.completeFile(for: "old", length: 10) == nil)
        #expect(cache.completeFile(for: "new", length: 10) != nil)
    }

    @Test func anAdoptionThatCantLandFailsAndLeavesNoPart() throws {
        let cache = AudioCache(.init(directory: directory, limit: .max))
        let source = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data(count: 10).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        #expect(cache.adopt(source, as: "song") && cache.completeFile(for: "song", length: 10) != nil)
        // A folder in the file's place, which no rename replaces
        try FileManager.default.createDirectory(at: directory.appending(path: "taken/inside"), withIntermediateDirectories: true)
        #expect(!cache.adopt(source, as: "taken"))
        #expect(!cache.adopt(source.appendingPathExtension("gone"), as: "gone"))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        #expect(Set(names) == ["song", "taken"], "no part left behind")
    }

    @Test func aDownloadTakesThePlayCachesCopiesOfTheSongAway() async throws {
        let playCache = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: playCache, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: playCache) }
        // A dash inside the video ID, and a part of another format still playing
        let (key, kept) = ("a-b-251", ["other-251", "a-b-249.\(UUID().uuidString).part"])
        for name in [key, "a-b-249"] + kept {
            try Data(count: 10).write(to: playCache.appending(path: name))
        }
        let downloader = AudioDownloader(directory: directory, playCache: playCache, proxy: { _ in })
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback"))
        let item = AudioItem(
            id: key, url: url, headers: [:], contentLength: 10, cacheKey: key, loudnessDB: 0, refresh: { _ in (url: url, headers: [:], fetch: nil) }
        )
        try await downloader.download(item) { _ in }
        #expect(AudioCache.isWhole(downloader.file(for: key), length: 10), "adopted with no network")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: playCache.path(percentEncoded: false))) == Set(kept))
    }

    @Test func namesFilesSafely() throws {
        let cache = AudioCache(.init(directory: directory, limit: 1 << 20))
        let part = try cache.makePart(for: "../escape")
        #expect(part.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL)
    }

    @Test func scansPackedRecordsWithShortLongAndMultibyteNames() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let names = (0..<160).map { "\($0)-音楽-" + String(repeating: "a", count: ($0 * 37) % 230) }
        for name in names { try Data([1]).write(to: directory.appending(path: name)) }
        let files = AudioCache.cachedFiles(in: directory, prefix: "")
        #expect(Set(files.map(\.lastPathComponent)) == Set(names))
        #expect(AudioCache(.init(directory: directory, limit: .max)).size() == Int64(names.count))
    }

    @Test func ignoresDirectoriesAndLinksWhenScanningAndClearing() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = FileManager.default
        let nested = directory.appending(path: "nested")
        let audio = nested.appending(path: "item")
        let link = directory.appending(path: "link-251")
        try files.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(count: 20).write(to: audio)
        try files.createSymbolicLink(at: link, withDestinationURL: audio)
        let cache = AudioCache(.init(directory: directory, limit: 10))
        #expect(cache.size() == 0)
        #expect(AudioCache.cachedFiles(in: directory, prefix: "").isEmpty)
        #expect(!cache.hasComplete(cacheKey: "link-251"))
        #expect(!cache.hasComplete(cacheKey: "nested"))
        cache.clear()
        #expect(files.fileExists(atPath: audio.path))
        #expect(files.fileExists(atPath: link.path))
    }

    @Test func externalRemovalLeavesRoomForTheNextCommit() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AudioCache(.init(directory: directory, limit: 20))
        try store("old", bytes: 10, age: 600, in: cache)
        try store("saved", bytes: 10, age: 300, in: cache)
        try FileManager.default.removeItem(at: directory.appending(path: "saved"))
        try store("new", bytes: 10, age: 0, in: cache)
        #expect(cache.hasComplete(cacheKey: "old"))
        #expect(cache.size() == 20)
    }

    @Test func adoptsCompletePlayCacheCopiesWithoutNetwork() async throws {
        let playCache = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: playCache, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: playCache) }
        try Data(count: 64).write(to: playCache.appending(path: "vid-251"))
        try Data(count: 32).write(to: playCache.appending(path: "vid-249"))
        let downloader = AudioDownloader(directory: directory, playCache: playCache, proxy: { _ in })
        #expect(await !downloader.adoptPlayCache(cacheKey: "vid-251", contentLength: 65), "mismatched length is not adopted")
        #expect(!AudioCache.isWhole(downloader.file(for: "vid-251"), length: 64))
        #expect(await downloader.adoptPlayCache(cacheKey: "vid-251", contentLength: 64))
        #expect(AudioCache.isWhole(downloader.file(for: "vid-251"), length: 64))
        #expect(try FileManager.default.contentsOfDirectory(atPath: playCache.path(percentEncoded: false)).isEmpty)
        #expect(await downloader.adoptPlayCache(cacheKey: "vid-251", contentLength: 64), "already downloaded stays adopted")
    }

    @Test func hasCompleteLeavesMtimeUntouchedAndCompleteFileThrottlesTouches() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AudioCache(.init(directory: directory, limit: 1 << 20))
        try store("song", bytes: 32, age: 120, in: cache)
        let path = directory.appending(path: "song").path(percentEncoded: false)
        func mtime() throws -> timespec {
            var info = stat()
            try #require(lstat(path, &info) == 0)
            return info.st_mtimespec
        }

        let aged = try mtime()
        #expect(cache.hasComplete(cacheKey: "song", contentLength: 32))
        let afterHasComplete = try mtime()
        #expect(afterHasComplete.tv_sec == aged.tv_sec && afterHasComplete.tv_nsec == aged.tv_nsec, "read-only check never touches mtime")

        // Past the 60 s window, completeFile updates mtime via utimensat
        #expect(cache.completeFile(for: "song", length: 32) != nil)
        let refreshed = try mtime()
        #expect(refreshed.tv_sec > aged.tv_sec + 60, "stale mtime refreshed on play")

        // Backdate by 10 s (still inside the 60 s throttle window) and verify completeFile skips touching disk
        let recent = Date.now.addingTimeInterval(-10)
        try FileManager.default.setAttributes([.modificationDate: recent], ofItemAtPath: path)
        let beforeRecentCheck = try mtime()
        #expect(cache.completeFile(for: "song", length: 32) != nil)
        let afterRecentCheck = try mtime()
        #expect(
            afterRecentCheck.tv_sec == beforeRecentCheck.tv_sec && afterRecentCheck.tv_nsec == beforeRecentCheck.tv_nsec,
            "recently touched mtime skipped inside 60 s window"
        )
    }

    @Test func tracksSizeAcrossOverwritesRemovalsAndLRUEviction() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AudioCache(.init(directory: directory, limit: 50))
        try store("a", bytes: 20, age: 600, in: cache)
        try store("b", bytes: 15, age: 300, in: cache)
        #expect(cache.size() == 35)

        // Overwriting an existing key adjusts tracked bytes by the delta
        try store("b", bytes: 25, age: 300, in: cache)
        #expect(cache.size() == 45)

        // Touching "a" makes it fresher than "b", so the next commit evicts "b"
        #expect(cache.completeFile(for: "a", length: 20) != nil)
        try store("c", bytes: 20, age: 0, in: cache)
        #expect(!cache.hasComplete(cacheKey: "b"))
        #expect(cache.hasComplete(cacheKey: "a") && cache.hasComplete(cacheKey: "c"))
        #expect(cache.size() == 40)

        cache.remove("a")
        #expect(cache.size() == 20)
        cache.clear()
        #expect(cache.size() == 0)
    }

    @Test func rescansBeforeSkippingEvictionAndKeepsInMemoryLRUInsideThrottleWindow() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // External write pushes disk usage past the cap while in-memory totalBytes stays under it
        let cache = AudioCache(.init(directory: directory, limit: 25))
        try store("first", bytes: 10, age: 300, in: cache)
        let external = directory.appending(path: "external")
        try Data(count: 20).write(to: external)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-600)], ofItemAtPath: external.path)
        // Shift folder mtime so makePart reliably spots the external change before recording its own mtime
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-10)], ofItemAtPath: directory.path)
        let part = try cache.makePart(for: "second")
        try Data(count: 10).write(to: part)
        cache.commit(part, as: "second")
        #expect(!cache.hasComplete(cacheKey: "external"), "needsRescan triggers eviction even when tracked bytes were under cap")
        #expect(cache.hasComplete(cacheKey: "first") && cache.hasComplete(cacheKey: "second"))
        #expect(cache.size() == 20)

        // Both files sit inside the 60 s throttle window; replaying the older one refreshes in-memory LRU without touching disk
        let firstPath = directory.appending(path: "first").path(percentEncoded: false)
        let secondPath = directory.appending(path: "second").path(percentEncoded: false)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-20)], ofItemAtPath: firstPath)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-10)], ofItemAtPath: secondPath)
        let seeded = AudioCache(.init(directory: directory, limit: 25))
        var before = stat()
        try #require(lstat(firstPath, &before) == 0)
        #expect(seeded.completeFile(for: "first", length: 10) != nil)
        var after = stat()
        try #require(lstat(firstPath, &after) == 0)
        #expect(
            after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec && after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
            "disk mtime stays untouched inside the 60 s window"
        )
        let third = try seeded.makePart(for: "third")
        try Data(count: 10).write(to: third)
        seeded.commit(third, as: "third")
        #expect(!seeded.hasComplete(cacheKey: "second"), "in-memory LRU keeps the just-played file and evicts the older one")
        #expect(seeded.hasComplete(cacheKey: "first") && seeded.hasComplete(cacheKey: "third"))
        #expect(seeded.size() == 20)
    }
}
