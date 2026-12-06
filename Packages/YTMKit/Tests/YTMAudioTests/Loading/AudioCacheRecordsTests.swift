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
}
