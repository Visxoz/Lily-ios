import Foundation
import Synchronization
import Testing
@testable import YTMAudio

struct WarmingTests {
    @Test func warmedItemCarriesOnFromDiskWhenPlayed() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 480_000))
        let source = RecordingByteSource(MemoryByteSource(files: ["one": file])) { $2 }
        let playback = OfflinePlayback(source: source)
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.warm(item) }
        for _ in 0..<200 where await playback.state({ $0.warmed?.loader.available ?? 0 }) < StreamLoader.warmLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        while await playback.state({ $0.clock.buffered }) < 1 {
            _ = await playback.render(seconds: 0.1)
        }
        #expect(source.noted == [0..<StreamLoader.warmLength, StreamLoader.warmLength..<Int64(file.count)], "on from the warm-up")
    }

    @Test func aGuessIsWarmedBesideTheNextItem() async throws {
        let files = ["one": try Fixtures.opusWebM(Fixtures.signal(frames: 48_000)), "two": try Fixtures.opusWebM(Fixtures.signal(frames: 48_000))]
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        playback.engine.send { $0.warm(one) }
        playback.engine.send { $0.warm(two, guess: true) }
        #expect(await playback.state { [$0.warmed?.item.cacheKey, $0.guessed?.item.cacheKey] } == [one.cacheKey, two.cacheKey])
        playback.engine.send { $0.warm(two) }
        #expect(await playback.state { [$0.warmed?.item.cacheKey, $0.guessed?.item.cacheKey] } == [two.cacheKey, nil], "the guess now next moves over")
    }

    @Test func warmedFetchIsPreservedAcrossTakeWarmedWithFreshItem() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 480_000))
        let warmed = RecordedFetch(file: file)
        let freshFetch = RecordedFetch(file: file)
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251&clen=\(file.count)&lmt=1&file=one"))
        let first = AudioItem(
            id: "one", url: url, headers: [:], contentLength: Int64(file.count), cacheKey: "one-251", loudnessDB: 0,
            refresh: { _ in (url: url, headers: [:], fetch: nil) }, fetch: warmed.bytes
        )
        let fresh = AudioItem(
            id: "one", url: url, headers: [:], contentLength: Int64(file.count), cacheKey: "one-251", loudnessDB: 0,
            refresh: { _ in (url: url, headers: [:], fetch: nil) }, fetch: freshFetch.bytes
        )
        let playback = OfflinePlayback(files: [:])
        playback.engine.send { $0.warm(first) }
        for _ in 0..<200 where await playback.state({ $0.warmed?.loader.available ?? 0 }) < StreamLoader.warmLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        playback.engine.send { $0.play(fresh, from: 0, paused: false, session: 1) }
        while await playback.state({ $0.clock.buffered }) < 1 {
            _ = await playback.render(seconds: 0.1)
        }
        #expect(warmed.ranges == [0..<StreamLoader.warmLength, StreamLoader.warmLength..<Int64(file.count)])
        #expect(freshFetch.ranges.isEmpty, "warmed SABR fetch is preserved across takeWarmed")
    }

    @Test func reusesAWarmedPartialDownloadAcrossRefreshedURLs() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 480_000))
        let source = RecordingByteSource(MemoryByteSource(files: ["one": file])) { url, headers, range in
            (url.absoluteString, headers["User-Agent"] ?? "", range)
        }
        let playback = OfflinePlayback(source: source)
        let firstURL = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251&clen=\(file.count)&lmt=1&file=one&sig=a"))
        let freshURL = try #require(URL(string: "https://rr2.googlevideo.com/videoplayback?itag=251&clen=\(file.count)&lmt=1&file=one&sig=b"))
        let first = AudioItem(id: "one", url: firstURL, headers: ["User-Agent": "old"], contentLength: Int64(file.count),
                              cacheKey: "one-251", loudnessDB: 0) { _ in (url: freshURL, headers: ["User-Agent": "new"], fetch: nil) }
        let fresh = AudioItem(id: "one", url: freshURL, headers: ["User-Agent": "new"], contentLength: Int64(file.count),
                              cacheKey: "one-251", loudnessDB: 0) { _ in (url: freshURL, headers: ["User-Agent": "new"], fetch: nil) }
        playback.engine.send { $0.warm(first) }
        for _ in 0..<200 where await playback.state({ $0.warmed?.loader.available ?? 0 }) < StreamLoader.warmLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        playback.engine.send { $0.play(fresh, from: 0, paused: false, session: 1) }
        while await playback.state({ $0.clock.buffered }) < 1 {
            _ = await playback.render(seconds: 0.1)
        }
        let noted = source.noted
        #expect(noted.count == 2)
        #expect(noted.first?.2 == 0..<StreamLoader.warmLength && noted.first?.1 == "old")
        #expect(noted.last?.2 == StreamLoader.warmLength..<Int64(file.count) && noted.last?.1 == "new", "reused bytes on disk with refreshed URL and headers")
    }

    @Test func keepWarmReplacesATinyWarmWithALargerPartialDownload() async throws {
        let large = try Fixtures.opusWebM(Fixtures.noise(frames: 960_000, seed: 7))
        let tiny = try Fixtures.opusWebM(Fixtures.signal(frames: 480_000))
        let stopAt = Int(StreamLoader.warmLength) + 16_384
        #expect(large.count > stopAt)
        let files = ["one": try Fixtures.opusWebM(Fixtures.signal(frames: 480_000)), "two": large, "tiny": tiny]
        let source = StallingByteSource(files: files, stalling: "two", after: stopAt)
        let playback = OfflinePlayback(source: source)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        let warmedItem = try AudioItem.fixture("tiny", in: files)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .gapless, session: 1) }
        for _ in 0..<400 where await playback.state({ $0.next?.loader.available ?? 0 }) < Int64(stopAt) {
            try await Task.sleep(for: .milliseconds(5))
        }
        playback.engine.send { $0.warm(warmedItem) }
        for _ in 0..<200 where await playback.state({ $0.warmed?.loader.available ?? 0 }) < StreamLoader.warmLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        playback.engine.send { $0.setNext(nil, .gapless, session: 1) }
        let kept = await playback.state { ($0.warmed?.item.cacheKey, $0.warmed?.loader.available) }
        #expect(kept.0 == two.cacheKey && kept.1 == Int64(stopAt), "larger partial download kept over tiny warm")
    }

    @Test func keepWarmPreservesIncomingTracksWarmUpWhenDroppingNext() async throws {
        let large = try Fixtures.opusWebM(Fixtures.noise(frames: 960_000, seed: 11))
        let incoming = try Fixtures.opusWebM(Fixtures.signal(frames: 480_000))
        let stopAt = Int(StreamLoader.warmLength) + 16_384
        #expect(large.count > stopAt && incoming.count > Int(StreamLoader.warmLength))
        let files = [
            "one": try Fixtures.opusWebM(Fixtures.signal(frames: 480_000)),
            "two": large,
            "three": incoming,
        ]

        // Playing a warmed track must not let clear() evict its warm-up with the dropped next track
        let playSource = RecordingByteSource(StallingByteSource(files: files, stalling: "two", after: stopAt)) { url, _, range in
            (url.absoluteString, range)
        }
        let playback = OfflinePlayback(source: playSource)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        let three = try AudioItem.fixture("three", in: files)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .gapless, session: 1) }
        for _ in 0..<400 where await playback.state({ $0.next?.loader.available ?? 0 }) < Int64(stopAt) {
            try await Task.sleep(for: .milliseconds(5))
        }
        playback.engine.send { $0.warm(three) }
        for _ in 0..<200 where await playback.state({ $0.warmed?.loader.available ?? 0 }) < StreamLoader.warmLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        playback.engine.send { $0.play(three, from: 0, paused: false, session: 2) }
        while await playback.state({ $0.clock.buffered }) < 1 {
            _ = await playback.render(seconds: 0.1)
        }
        let threeRanges = playSource.noted.filter { $0.0.contains("three") }.map(\.1)
        #expect(
            threeRanges == [0..<StreamLoader.warmLength, StreamLoader.warmLength..<Int64(incoming.count)],
            "play reuses incoming warm-up instead of evicting it in clear()"
        )

        // Setting next to a warmed track must not let dropNext() evict its warm-up with the outgoing next track
        let nextSource = RecordingByteSource(StallingByteSource(files: files, stalling: "two", after: stopAt)) { url, _, range in
            (url.absoluteString, range)
        }
        let nextPlayback = OfflinePlayback(source: nextSource)
        nextPlayback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        nextPlayback.engine.send { $0.setNext(two, .gapless, session: 1) }
        for _ in 0..<400 where await nextPlayback.state({ $0.next?.loader.available ?? 0 }) < Int64(stopAt) {
            try await Task.sleep(for: .milliseconds(5))
        }
        nextPlayback.engine.send { $0.warm(three) }
        for _ in 0..<200 where await nextPlayback.state({ $0.warmed?.loader.available ?? 0 }) < StreamLoader.warmLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        nextPlayback.engine.send { $0.setNext(three, .gapless, session: 1) }
        for _ in 0..<200 where await nextPlayback.state({ $0.next?.loader.available ?? 0 }) < Int64(incoming.count) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let nextThreeRanges = nextSource.noted.filter { $0.0.contains("three") }.map(\.1)
        #expect(
            nextThreeRanges == [0..<StreamLoader.warmLength, StreamLoader.warmLength..<Int64(incoming.count)],
            "setNext reuses incoming warm-up instead of evicting it in dropNext()"
        )
    }
}

private final class RecordedFetch: Sendable {
    private let file: Data
    private let asked = Mutex<[Range<Int64>]>([])

    init(file: Data) {
        self.file = file
    }

    var ranges: [Range<Int64>] { asked.withLock { $0 } }

    func bytes(_ range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        asked.withLock { $0.append(range) }
        let file = file
        return AsyncThrowingStream { continuation in
            let end = Int(min(range.upperBound, Int64(file.count)))
            var offset = Int(range.lowerBound)
            while offset < end {
                let next = min(offset + 4_096, end)
                continuation.yield(file.subdata(in: offset..<next))
                offset = next
            }
            continuation.finish()
        }
    }
}
