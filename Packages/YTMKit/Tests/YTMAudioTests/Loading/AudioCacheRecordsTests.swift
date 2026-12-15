import Foundation
import Testing
@testable import YTMAudio

struct AudioCacheRecordsTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func commit(_ key: String, record: Data?, bytes: Int = 10, in cache: AudioCache) throws {
        let part = try cache.makePart(for: key)
        try Data(count: bytes).write(to: part)
        cache.commit(part, as: key, record: record)
    }

    @Test func aWholeFileCarriesItsRecord() throws {
        let cache = AudioCache(.init(directory: directory, limit: 1 << 20))
        try commit("song-251", record: Data("251".utf8), in: cache)
        try commit("song-140", record: Data("140".utf8), in: cache)
        try commit("songs-251", record: Data("other".utf8), in: cache)
        try commit("song-249", record: nil, in: cache)
        try AudioCache.keep(Data("part".utf8), on: cache.makePart(for: "song-250"))
        #expect(Set(cache.records(prefix: "song-")) == [Data("251".utf8), Data("140".utf8)], "nor another song's, one without, or a part")
        #expect(cache.size() == 40, "the records are not files of their own")
        #expect(Set(AudioCache.recordedKeys(in: directory)) == ["song-251", "song-140", "songs-251"], "only whole files with a record")
    }

    @Test func prefixLookupKeepsFormatsTogetherAcrossEdits() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AudioCache(.init(directory: directory, limit: 1 << 20))
        for key in ["z-251", "a-b-251", "a-ba-251", "a-140", "a-b-140"] {
            try commit(key, record: Data(key.utf8), in: cache)
        }
        try commit("a-b-251", record: Data("replacement".utf8), in: cache)
        func records(_ prefix: String) -> [String] {
            cache.records(prefix: prefix).map { String(decoding: $0, as: UTF8.self) }.sorted()
        }
        #expect(records("a-b-") == ["a-b-140", "replacement"])
        #expect(records("a-b") == ["a-b-140", "a-ba-251", "replacement"])
        #expect(records("a-140") == ["a-140"])
        #expect(records("z-") == ["z-251"])
        #expect(records("0").isEmpty && records("b-").isEmpty && records("zz").isEmpty)
        cache.remove("a-b-140")
        cache.remove("a-b-249")
        cache.remove("zzz")
        #expect(records("a-b-") == ["replacement"])
        cache.index.remove(["a-ba-251", "z-251"])
        #expect(records("") == ["a-140", "replacement"])
        cache.removeAll(except: ["a-b-251"])
        #expect(records("") == ["replacement"])
    }

    @Test func prefixLookupMatchesWholeCharactersBeforeAndAfterReload() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = AudioCache.Location(directory: directory, limit: 1 << 20)
        let cache = AudioCache(location)
        let keys = ["b-\u{301}-251", "b-π-251", "b-251", "café-251"]
        for key in keys { try commit(key, record: Data(key.utf8), in: cache) }
        for opened in [cache, AudioCache(location)] {
            for prefix in ["b-", "b-\u{301}", "cafe\u{301}-"] {
                let expected = keys.filter { $0.hasPrefix(prefix) }.map { Data($0.utf8) }
                #expect(Set(opened.records(prefix: prefix)) == Set(expected))
            }
        }
    }

    @Test func safeNamesKeepOnlyLettersNumbersDashesAndUnderscores() {
        #expect(AudioCache.safeName("aZ09_-251") == "aZ09_-251")
        #expect(AudioCache.safeName("../a/b?c") == "___a_b_c")
        #expect(AudioCache.safeName("café/東京-251") == "café_東京-251")
    }

    @Test func aFinishedDownloadKeepsItsItemsRecord() async throws {
        let cache = AudioCache(.init(directory: directory, limit: 1 << 20))
        let file = Data(count: 3_000)
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251&clen=3000&lmt=1&file=song"))
        let item = AudioItem(
            id: "song", url: url, headers: [:], contentLength: 3_000, cacheKey: "song-251", loudnessDB: 0,
            refresh: { _ in (url: url, headers: [:], fetch: nil) }, record: { Data("stream".utf8) }
        )
        let loader = try StreamLoader(item: item, cache: cache)
        #expect(cache.records(prefix: "song-").isEmpty, "not while the part is under way")
        let failure = await loader.run(source: MemoryByteSource(files: ["song": file]))
        #expect(failure == nil)
        #expect(cache.records(prefix: "song-") == [Data("stream".utf8)])
    }

    @Test func aWholeFileOpenedAgainTakesTheOpeningStreamsRecord() throws {
        let cache = AudioCache(.init(directory: directory, limit: 1 << 20))
        try commit("song-251", record: nil, bytes: 3_000, in: cache)
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251&clen=3000&lmt=1&file=song"))
        let item = AudioItem(
            id: "song", url: url, headers: [:], contentLength: 3_000, cacheKey: "song-251", loudnessDB: 0,
            refresh: { _ in (url: url, headers: [:], fetch: nil) }, record: { Data("asked".utf8) }
        )
        let loader = try StreamLoader(item: item, cache: cache)
        #expect(loader.playsCopy)
        #expect(cache.records(prefix: "song-") == [Data("asked".utf8)])
    }

    @Test func theRecordGoesWithItsFile() throws {
        let cache = AudioCache(.init(directory: directory, limit: 15))
        try commit("old-251", record: Data("old".utf8), in: cache)
        try FileManager.default.setAttributes(
            [.modificationDate: Date.now.addingTimeInterval(-600)], ofItemAtPath: directory.appending(path: "old-251").path
        )
        try commit("new-251", record: Data("new".utf8), in: cache)
        #expect(cache.records(prefix: "old-").isEmpty, "evicted")
        #expect(cache.records(prefix: "new-") == [Data("new".utf8)])
        cache.clear()
        #expect(cache.records(prefix: "new-").isEmpty, "cleared")
    }

    @Test func indexStaysInSyncAcrossMutationsAndReload() throws {
        let index = AudioCache.Index(directory: directory)
        #expect(index.records(prefix: "song-") == nil, "nil until the initial scan finishes")
        let cache = AudioCache(.init(directory: directory, limit: 1 << 20), index: index)
        #expect(index.records(prefix: "song-") == [])
        try commit("a-251", record: Data("a".utf8), in: cache)
        try commit("b-251", record: Data("b".utf8), in: cache)
        try commit("c-251", record: Data("c".utf8), in: cache)
        #expect(index.records(prefix: "a-") == [Data("a".utf8)])
        #expect(cache.records(prefix: "missing-").isEmpty)
        cache.remove("a-251")
        #expect(index.records(prefix: "a-") == [])
        cache.removeAll(except: ["c-251"])
        #expect(index.records(prefix: "b-") == [])
        #expect(index.records(prefix: "c-") == [Data("c".utf8)])
        // Reloading over the same folder populates a fresh index from disk, skipping parts
        _ = try cache.makePart(for: "c-250")
        let reloaded = AudioCache.Index(directory: directory)
        _ = AudioCache(.init(directory: directory, limit: 1 << 20), index: reloaded)
        #expect(reloaded.records(prefix: "c-") == [Data("c".utf8)])
    }

    @Test func buffersRemovalsBeforeInitialScanCompletes() throws {
        let seed = AudioCache(.init(directory: directory, limit: 1 << 20))
        try commit("a-251", record: Data("a".utf8), in: seed)
        try commit("b-251", record: Data("b".utf8), in: seed)

        let index = AudioCache.Index(directory: directory)
        index.remove(AudioCache.safeName("a-251"))
        let cache = AudioCache(.init(directory: directory, limit: 1 << 20), index: index)
        #expect(index.records(prefix: "a-") == [], "removal before scan isn't undone by populate")
        #expect(index.records(prefix: "b-") == [Data("b".utf8)])
        #expect(cache.records(prefix: "a-").isEmpty)
    }

    @Test func prunesMissingFilesWithoutPruningFilesMissingAnAttribute() throws {
        let index = AudioCache.Index(directory: directory)
        let cache = AudioCache(.init(directory: directory, limit: 1 << 20), index: index)
        try commit("gone-251", record: Data("gone".utf8), in: cache)
        try commit("bare-251", record: nil, in: cache)

        let gone = directory.appending(path: "gone-251")
        let bare = directory.appending(path: "bare-251")
        try FileManager.default.removeItem(at: gone)
        #expect(AudioCache.record(of: gone) == .missingFile)
        #expect(AudioCache.record(of: bare) == .noRecord)
        #expect(index.records(prefix: "gone-") == [])
        #expect(index.records(prefix: "bare-") == [])

        // Recreating the file behind the index's back shows gone-251 was pruned, while bare-251 stayed
        try Data(count: 10).write(to: gone)
        AudioCache.keep(Data("back".utf8), on: gone)
        #expect(index.records(prefix: "gone-") == [], "gone-251 was pruned on ENOENT")
        AudioCache.restamp(Data("stamped".utf8), on: bare)
        #expect(index.records(prefix: "bare-") == [Data("stamped".utf8)], "bare-251 survived ENOATTR")
    }
}
