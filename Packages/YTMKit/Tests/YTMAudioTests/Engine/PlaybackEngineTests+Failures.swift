import Foundation
import Testing
@testable import YTMAudio

extension PlaybackEngineTests {
    @Test func reportsAStreamThatWillNotDownload() async throws {
        let stale = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251&clen=100&lmt=1&file=gone"))
        let item = AudioItem(id: "gone", url: stale, headers: [:], contentLength: 100, cacheKey: "gone-\(UUID())", loudnessDB: 0) { _ in
            (url: stale, headers: [:], fetch: nil)
        }
        let (stream, sink) = AsyncStream.makeStream(of: PlaybackEngine.Stamped.self)
        let cache = AudioCache.Location(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), limit: 1 << 20)
        let engine = PlaybackEngine(output: .offline(sampleRate: 48_000), source: MemoryByteSource(files: [:], refuseFrom: 0), cache: cache, events: sink)
        engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        var events: [AudioEvent] = []
        for await stamped in stream {
            events.append(stamped.event)
            if case .failed = stamped.event { break }
        }
        engine.send { $0.shutDown() }
        #expect(events == [.buffering(true), .failed(id: "gone", message: AudioFailure.refused.message)])
    }

    @Test(arguments: [false, true]) func saysAFailedItemPlayedTheCopyKept(unreadable: Bool) async throws {
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251&clen=4096&lmt=1"))
        let key = "kept-\(UUID())"
        let item = AudioItem(id: "kept", url: url, headers: [:], contentLength: 4096, cacheKey: key, loudnessDB: 0) { _ in
            (url: url, headers: [:], fetch: nil)
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appending(path: key)
        try Data(repeating: 0x55, count: 4096).write(to: copy)
        if unreadable { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: copy.path(percentEncoded: false)) }
        let (stream, sink) = AsyncStream.makeStream(of: PlaybackEngine.Stamped.self)
        let cache = AudioCache.Location(directory: directory, limit: 1 << 20)
        let engine = PlaybackEngine(output: .offline(sampleRate: 48_000), source: MemoryByteSource(files: [:], refuseFrom: 0), cache: cache, events: sink)
        engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        var fromCopy: [Bool] = []
        for await stamped in stream {
            guard case .failed(_, _, let played) = stamped.event else { continue }
            fromCopy.append(played)
            if fromCopy.count == 2 { break }
            // As the player drops the copy then plays the song again
            engine.send { $0.cache.remove(key) }
            engine.send { $0.play(item, from: 0, paused: false, session: 2) }
        }
        engine.send { $0.shutDown() }
        #expect(fromCopy == [true, false], "the copy failed, then the stream it fell back to")
    }

    @Test func neverKeepsAStreamThatFailedAsItsDownloadCarriesOn() async throws {
        let length = 2 * StreamLoader.rangeLength
        let source = GatedByteSource(file: Data(repeating: 0x55, count: Int(length)), gated: StreamLoader.rangeLength)
        let playback = OfflinePlayback(source: source)
        let item = try AudioItem.fixture("junk", length: Int(length))
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let failed = { playback.events.contains { if case .failed(_, _, false) = $0 { true } else { false } } }
        for _ in 0..<1_000 where !failed() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(failed())
        source.open()
        var kept = false
        for _ in 0..<50 where !kept {
            try await Task.sleep(for: .milliseconds(10))
            kept = await playback.state { $0.cache.completeFile(for: item.cacheKey, length: length) != nil }
        }
        #expect(!kept, "its download stopped with the failure")
    }
}
