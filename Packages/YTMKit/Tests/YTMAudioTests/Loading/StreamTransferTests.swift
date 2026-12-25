import Foundation
import Synchronization
import Testing
@testable import YTMAudio

struct StreamTransferTests {
    private let block = StreamLoader.rangeLength
    private let directory = TempDirectory()

    private func makeLoader(_ item: AudioItem) throws -> StreamLoader {
        let cache = AudioCache(.init(directory: directory.url, limit: .max))
        return try StreamLoader(item: item, cache: cache, baseRetryDelay: .zero)
    }

    @Test func shortAnswersKeepTheNextRequestAndDeliverEveryByteOnce() async throws {
        let length = 2 * block + block / 2
        let step = 128 << 10
        var song = Data()
        for i in 0..<Int(length) / step { song.append(Data(repeating: UInt8(i), count: step)) }
        let server = ShortAnswers(song: song, limit: step)
        let source = RecordingByteSource(server) { $2.lowerBound }
        let item = try AudioItem.fixture("song", length: song.count)
        let loader = try makeLoader(item)
        var received = Data()
        let failure = await loader.run(source: source) { received.append($0) }
        #expect(failure == nil && loader.isComplete)
        #expect(received == song)
        let sent = server.sent.withLock { $0 }
        #expect(sent == song.count)
        #expect(source.noted.sorted() == Array(stride(from: Int64(0), to: length, by: step)))
        let saved = directory.url.appending(path: item.cacheKey)
        #expect(try Data(contentsOf: saved) == song)
    }

    @Test(arguments: [120_000, Int(StreamLoader.initialRangeLength)])
    func pauseDuringTheFirstRangeStopsAtThePauseCushion(first: Int) async throws {
        let song = StreamLoaderTests.patternData(count: Int(block))
        let item = try AudioItem.fixture("song", length: song.count)
        let driver = try LoaderDriver(item: item, directory: directory.url)
        let start = HeldStart(song: song)
        let source = RecordingByteSource(start) { $2 }
        let received = Mutex(Data())
        await driver.start(source: source) { piece in received.withLock { $0.append(piece) } }
        start.first.continuation.yield(song.prefix(first))
        try await waitSettled { await driver.available() == Int64(first) }
        await driver.setPaused(true)
        let end = StreamLoader.secondRangeLength
        let paused = StreamLoader.initialRangeLength
        start.first.continuation.yield(song[first..<Int(end)])
        start.first.continuation.finish()
        try await waitSettled { await driver.available() >= paused }
        #expect(await driver.available() == paused)
        #expect(source.noted == [0..<end])
        await driver.setUpcomingCap(StreamLoader.upcomingLimit)
        await driver.setPaused(false)
        #expect(await driver.finish() == nil)
        #expect(await driver.isComplete())
        #expect(source.noted == [0..<end, paused..<end, end..<block])
        let heard = received.withLock { $0 }
        #expect(heard == song)
    }

    @Test func cancelledWarmUpNeverStartsTheTransfer() async throws {
        let item = try AudioItem.fixture("song", length: Int(block))
        let source = RecordingByteSource(MemoryByteSource(files: [:])) { $2 }
        let available = try await Task {
            let loader = try makeLoader(item)
            withUnsafeCurrentTask { $0?.cancel() }
            await loader.warm(source: source)
            return loader.available
        }.value
        #expect(available == 0 && source.noted.isEmpty)
    }

    @Test func skippingAtThePrefetchThresholdDoesNotAskForMore() async throws {
        let song = Data(count: Int(2 * block))
        let item = try AudioItem.fixture("song", length: song.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": song], piece: Int(StreamLoader.aheadAfter))) { $2 }
        let available = try await Task {
            let loader = try makeLoader(item)
            _ = await loader.run(source: source) { _ in withUnsafeCurrentTask { $0?.cancel() } }
            return loader.available
        }.value
        #expect(available == StreamLoader.aheadAfter)
        #expect(source.noted == [0..<block])
    }

    @Test func retriesDoNotKeepOrderingTheRangeAfterTheFailedOne() async throws {
        let item = try AudioItem.fixture("song", length: Int(3 * block))
        let source = RecordingByteSource(RefusingServer(after: block, status: 503)) { $2.lowerBound }
        let loader = try makeLoader(item)
        #expect(await loader.run(source: source) == .download)
        #expect(source.noted.count { $0 == block } > 1)
        #expect(source.noted.count { $0 == 2 * block } == 1)
        #expect(!loader.isComplete)
    }

    @Test func anUnsatisfiableRangeIsNotRetried() async throws {
        let item = try AudioItem.fixture("song", length: Int(block))
        let source = RecordingByteSource(RefusingServer(after: 0, status: 416)) { $2 }
        let loader = try makeLoader(item)
        #expect(await loader.run(source: source) == .download)
        #expect(source.noted == [0..<block])
        #expect(!loader.isComplete)
    }

    @Test func aCheapOnlyItemTheSystemRefusesFailsAtOnce() async throws {
        let plain = try AudioItem.fixture("song", length: Int(block))
        let item = AudioItem(
            id: plain.id, url: plain.url, headers: [:], contentLength: plain.contentLength, cacheKey: plain.cacheKey,
            loudnessDB: 0, refresh: plain.refresh, cheapOnly: true
        )
        let source = RecordingByteSource(CellularRefused()) { $2 }
        let loader = try makeLoader(item)
        #expect(await loader.run(source: source) == .dropped)
        #expect(source.noted == [0..<block], "not ridden out")
    }

    @Test func aPinnedFileThatIsntTheOneCheckedOrWontAnswerFailsAtOnce() async throws {
        let plain = try AudioItem.fixture("song", length: Int(block))
        let item = AudioItem(
            id: plain.id, url: plain.url, headers: [:], contentLength: plain.contentLength, cacheKey: plain.cacheKey,
            loudnessDB: 0, refresh: plain.refresh, cheapOnly: true,
            pinned: AudioItem.Pinned(admits: { _ in true }, head: Data("fLaC".utf8), total: plain.contentLength, reachable: { true }, admitsAddress: nil)
        )
        let swapped = RecordingByteSource(Failing(error: ByteSourceError.notTheFile)) { $2 }
        let first = try makeLoader(item)
        #expect(await first.run(source: swapped) == .damaged)
        #expect(swapped.noted == [0..<block], "never asked again")
        let silent = RecordingByteSource(Failing(error: URLError(.timedOut))) { $2 }
        let second = try makeLoader(item)
        #expect(await second.run(source: silent) == .dropped)
        #expect(silent.noted == [0..<block], "not ridden out while the phone has a network")
        let unpinned = RecordingByteSource(MemoryByteSource(files: [:])) { $2 }
        let third = try makeLoader(item)
        #expect(await third.run(source: unpinned) == .damaged, "a source that can't keep to the pin refuses")
    }

    @Test func aPinnedFileComesWholeInLongRangesWhilePlayingOnly() async throws {
        let pace = StreamLoader.Pace(paced: true, eager: true, total: 40 * block)
        #expect(pace.allowedEnd() == .max, "playing, so the whole file")
        pace.setUpcomingCap(StreamLoader.upcomingLimit)
        #expect(pace.allowedEnd() == StreamLoader.upcomingLimit, "a queued song keeps to its head")
        pace.setUpcomingCap(nil)
        pace.setPaused(true)
        #expect(pace.allowedEnd() == StreamLoader.pauseCushion, "paused, it's paced as any other")

        let song = StreamLoaderTests.patternData(count: Int(17 * block))
        let plain = try AudioItem.fixture("song", length: song.count)
        let item = AudioItem(
            id: plain.id, url: plain.url, headers: [:], contentLength: plain.contentLength, cacheKey: plain.cacheKey,
            loudnessDB: 0, refresh: plain.refresh, cheapOnly: true,
            pinned: AudioItem.Pinned(admits: { _ in true }, head: Data("fLaC".utf8), total: plain.contentLength, reachable: { true }, admitsAddress: nil)
        )
        let source = RecordingByteSource(Pinnable(files: ["song": song])) { $2 }
        let loader = try StreamLoader(item: item, cache: AudioCache(.init(directory: directory.url, limit: .max)), paced: true, baseRetryDelay: .zero)
        var received = Data()
        #expect(await loader.run(source: source) { received.append($0) } == nil && loader.isComplete)
        #expect(received == song)
        let long = StreamLoader.pinnedRangeLength
        #expect(source.noted == [0..<long, long..<2 * long, 2 * long..<17 * block])
    }

    /// A seek on in the range under way, then a pause, leaves the range to reach it rather than asking again from there
    @Test(arguments: [false, true]) func aPausedSeekWithinTheRangeUnderWayKeepsIt(pinned: Bool) async throws {
        let song = StreamLoaderTests.patternData(count: Int(4 * block))
        let plain = try AudioItem.fixture("song", length: song.count)
        let item = AudioItem(
            id: plain.id, url: plain.url, headers: [:], contentLength: plain.contentLength, cacheKey: plain.cacheKey,
            loudnessDB: 0, refresh: plain.refresh,
            pinned: pinned
                ? AudioItem.Pinned(admits: { _ in true }, head: Data("fLaC".utf8), total: plain.contentLength, reachable: { true }, admitsAddress: nil)
                : nil
        )
        let (heldAtPause, seek): (Int64, Int64) = pinned ? (1_126_400, 1_572_864) : (102_400, 270_000)
        let source = RecordingByteSource(Pinnable(files: ["song": song])) { $2 }
        let loader = try StreamLoader(item: item, cache: AudioCache(.init(directory: directory.url, limit: .max)), paced: true, baseRetryDelay: .zero)
        var received = Data()
        let failure = await loader.run(source: source) { piece in
            received.append(piece)
            if Int64(received.count) == heldAtPause {
                loader.setPaused(true)
                loader.readPosition = seek
            } else if Int64(received.count) > seek + 100_000 {
                loader.setPaused(false)
                loader.setPlaybackByte(4 * block)
            }
        } onElsewhere: {
            // Only a second request starting at the seek gets here, let on so the check below fails rather than hangs
            loader.setPaused(false)
            loader.setPlaybackByte(4 * block)
        }
        #expect(failure == nil && received == song)
        #expect(source.noted.count { $0.contains(seek) } == 1)
    }

    @Test func impossibleSizesCannotOverflowARefillOrStartADownload() async throws {
        let pace = StreamLoader.Pace(paced: true, total: .max)
        pace.setReadPosition(.max)
        #expect(pace.allowedEnd() == .max)
        pace.setPaused(true)
        #expect(pace.shouldWait(for: 0))
        let downloader = AudioDownloader(directory: directory.url, playCache: directory.url.appending(path: "play")) { _ in
            Issue.record("The downloader opened a connection")
        }
        let item = try AudioItem.fixture("song", length: .max)
        await #expect(throws: AudioFailure.storage) { try await downloader.download(item) { _ in } }
    }
}

private final class ShortAnswers: ByteSource {
    let song: Data
    let limit: Int
    let sent = Mutex(0)

    init(song: Data, limit: Int) {
        self.song = song
        self.limit = limit
    }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let end = min(range.upperBound, range.lowerBound + Int64(limit))
        let body = song[Int(range.lowerBound)..<Int(end)]
        sent.withLock { $0 += body.count }
        return AsyncThrowingStream {
            $0.yield(body)
            $0.finish()
        }
    }
}

/// Serves a pinned request as a plain one, as the real source does once its checks pass
private struct Pinnable: ByteSource {
    let files: [String: Data]

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        MemoryByteSource(files: files).bytes(of: url, headers: headers, range: range)
    }

    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, cheapOnly: Bool, pinned: AudioItem.Pinned?,
        onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error> {
        bytes(of: url, headers: headers, range: range)
    }
}

private struct HeldStart: ByteSource {
    let first = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
    let song: Data

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        if range.lowerBound == 0 { return first.stream }
        return MemoryByteSource(files: ["song": song]).bytes(of: url, headers: headers, range: range)
    }
}

private struct Failing: ByteSource {
    let error: any Error & Sendable

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }

    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, cheapOnly: Bool, pinned: AudioItem.Pinned?,
        onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error> {
        bytes(of: url, headers: headers, range: range)
    }
}

private struct CellularRefused: ByteSource {
    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let reason = URLError.NetworkUnavailableReason.cellular.rawValue
        let error = URLError(.notConnectedToInternet, userInfo: [NSURLErrorNetworkUnavailableReasonKey: reason])
        return AsyncThrowingStream { $0.finish(throwing: error) }
    }

    /// As the system does for a cheap-only request on mobile data
    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, cheapOnly: Bool, pinned: AudioItem.Pinned?,
        onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error> {
        bytes(of: url, headers: headers, range: range)
    }
}

private struct RefusingServer: ByteSource {
    let after: Int64
    let status: Int

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        if range.lowerBound >= after {
            return AsyncThrowingStream { $0.finish(throwing: ByteSourceError.status(status)) }
        }
        return MemoryByteSource(files: ["song": Data(count: Int(after))]).bytes(of: url, headers: headers, range: range)
    }
}
