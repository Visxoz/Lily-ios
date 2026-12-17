import Foundation
import Testing
@testable import YTMAudio

@MainActor
struct AudioPlayerTests {
    private func player(serving files: [String: Data]) -> AudioPlayer {
        let cache = AudioCache.Location(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), limit: 1 << 26)
        return AudioPlayer(output: .offline(sampleRate: Fixtures.rate), source: MemoryByteSource(files: files), cache: cache)
    }

    @Test func dropsTheEventsOfWhatPlayReplaced() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 24_000))
        let player = player(serving: ["a": file, "b": file])
        player.play(try .fixture("a", length: file.count))
        player.play(try .fixture("b", length: file.count))
        var events = player.events.makeAsyncIterator()
        var seen: [AudioEvent] = []
        while seen.count < 3, let event = await events.next() {
            seen.append(event)
        }
        #expect(seen == [.buffering(true), .started(id: "b"), .buffering(false)])
        #expect(player.isPlaying)
        player.pause()
        #expect(!player.isPlaying)
        player.stop()
        player.resume()
        #expect(!player.isPlaying, "nothing to resume after a stop")
    }

    @Test func mutesWithNothingPlaying() {
        let player = player(serving: [:])
        player.isMuted = true
        player.isMuted = false
        #expect(!player.isMuted)
        #expect(player.currentTime == 0 && player.duration == nil)
    }

    @Test func readsAndDropsCachedRecordsOffMainActor() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let seed = AudioCache(.init(directory: directory, limit: 1 << 20))
        let part = try seed.makePart(for: "song-251")
        try Data(count: 64).write(to: part)
        let record = Data("stream-record".utf8)
        seed.commit(part, as: "song-251", record: record)

        let player = AudioPlayer(
            output: .offline(sampleRate: Fixtures.rate), source: MemoryByteSource(files: [:]),
            cache: AudioCache.Location(directory: directory, limit: 1 << 20)
        )
        let hit = await Task.detached { await player.cachedRecords(prefix: "song-") }.value
        let miss = await Task.detached { await player.cachedRecords(prefix: "other-") }.value
        #expect(hit == [record])
        #expect(miss.isEmpty)

        player.removeCachedCopy("song-251")
        let afterDrop = await Task.detached { await player.cachedRecords(prefix: "song-") }.value
        #expect(afterDrop.isEmpty)
    }

    @Test func removeCachedCopyBeforeCacheInitHidesRecord() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let seed = AudioCache(.init(directory: directory, limit: 1 << 20))
        for (key, value) in [("song-251", "stale"), ("keep-251", "keep")] {
            let part = try seed.makePart(for: key)
            try Data(count: 64).write(to: part)
            seed.commit(part, as: key, record: Data(value.utf8))
        }

        let player = AudioPlayer(
            output: .offline(sampleRate: Fixtures.rate), source: MemoryByteSource(files: [:]),
            cache: AudioCache.Location(directory: directory, limit: 1 << 20)
        )
        // Runs before the engine's initial cache scan finishes
        player.removeCachedCopy("song-251")
        let dropped = await Task.detached { await player.cachedRecords(prefix: "song-") }.value
        let kept = await Task.detached { await player.cachedRecords(prefix: "keep-") }.value
        #expect(dropped.isEmpty)
        #expect(kept == [Data("keep".utf8)])
    }

    @Test func preparesBeforePlaying() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 24_000))
        let player = player(serving: ["a": file])
        player.prepare()
        player.play(try .fixture("a", length: file.count))
        var events = player.events.makeAsyncIterator()
        var seen: [AudioEvent] = []
        while seen.count < 3, let event = await events.next() {
            seen.append(event)
        }
        #expect(seen == [.buffering(true), .started(id: "a"), .buffering(false)])
    }

    @Test func downloaderSharesPlayersHTTPByteSource() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let player = AudioPlayer(proxy: { _ in })
        let downloader = AudioDownloader(directory: directory, sharing: player)
        let shared = await downloader.source
        #expect(shared as AnyObject === player.source as AnyObject)
    }
}
