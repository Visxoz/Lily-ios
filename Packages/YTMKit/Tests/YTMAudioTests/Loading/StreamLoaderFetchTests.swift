import Foundation
import Synchronization
import Testing
@testable import YTMAudio

/// Serves a file a piece per read, noting each range asked and how far it was read
private final class Fetches: Sendable {
    static let piece: Int64 = 4_096
    private let file: Data
    private let state = Mutex<(asked: [Range<Int64>], reached: [Int64])>(([], []))

    init(_ file: Data) {
        self.file = file
    }

    var asked: [Range<Int64>] { state.withLock(\.asked) }
    var reached: [Int64] { state.withLock(\.reached) }

    func bytes(_ range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let index = state.withLock { state in
            state.asked.append(range)
            state.reached.append(range.lowerBound)
            return state.asked.count - 1
        }
        let end = min(range.upperBound, Int64(file.count))
        return AsyncThrowingStream { [self] in
            let at = state.withLock { state -> Int64? in
                let at = state.reached[index]
                guard at < end else { return nil }
                state.reached[index] = min(at + Self.piece, end)
                return at
            }
            return at.map { file.subdata(in: Int($0)..<Int(min($0 + Self.piece, end))) }
        }
    }
}

/// Items whose bytes come through `fetch`, as SABR streams do, never through the loader's source
struct StreamLoaderFetchTests {
    private let megabyte = StreamLoader.rangeLength
    private let cache = AudioCache(.init(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), limit: 16 << 20))
    /// Any request here is a failure
    private let source = RecordingByteSource(MemoryByteSource(files: [:])) { $2 }

    private func file(megabytes: Int64) -> Data {
        Data((0..<Int(megabytes * megabyte + 100)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    }

    private func item(_ fetches: Fetches, length: Int) throws -> AudioItem {
        let base = try AudioItem.fixture("song", length: length)
        return AudioItem(
            id: base.id, url: base.url, headers: [:], contentLength: base.contentLength, cacheKey: base.cacheKey, loudnessDB: 0,
            refresh: base.refresh, fetch: fetches.bytes
        )
    }

    @Test func asksForTheWholeFileInOneRange() async throws {
        let file = file(megabytes: 3)
        let fetches = Fetches(file)
        let loader = try StreamLoader(item: item(fetches, length: file.count), cache: cache)
        var received = Data()
        let failure = await loader.run(source: source) { received.append($0) }
        #expect(failure == nil && received == file && loader.isComplete)
        #expect(fetches.asked == [0..<Int64(file.count)])
        #expect(source.noted.isEmpty)
    }

    @Test func warmsThroughTheFetch() async throws {
        let file = file(megabytes: 1)
        let fetches = Fetches(file)
        let loader = try StreamLoader(item: item(fetches, length: file.count), cache: cache)
        await loader.warm(source: source)
        #expect(fetches.asked == [0..<StreamLoader.warmLength] && loader.available == StreamLoader.warmLength)
        #expect(source.noted.isEmpty)
    }

    @Test func keepsItsRangeForASeekItReachesWithinAMegabyte() async throws {
        let file = file(megabytes: 3)
        let fetches = Fetches(file)
        let loader = try StreamLoader(item: item(fetches, length: file.count), cache: cache)
        var received = Data()
        let failure = await loader.run(source: source) { piece in
            if received.isEmpty { loader.readPosition = megabyte + 10 }
            received.append(piece)
        }
        #expect(failure == nil && received == file)
        #expect(fetches.asked == [0..<Int64(file.count)])
        #expect(source.noted.isEmpty)
    }

    @Test func breaksToANewFetchForASeekFurtherAhead() async throws {
        let file = file(megabytes: 3)
        let total = Int64(file.count)
        let fetches = Fetches(file)
        let item = try item(fetches, length: file.count)
        let loader = try StreamLoader(item: item, cache: cache)
        var received = Data()
        let failure = await loader.run(source: source) { piece in
            if received.isEmpty { loader.readPosition = 2 * megabyte + 10 }
            received.append(piece)
        }
        #expect(failure == nil && received == file && loader.isComplete)
        let piece = Fetches.piece
        #expect(fetches.asked == [0..<total, 2 * megabyte..<total, piece..<2 * megabyte], "the seek's block, then the gap")
        #expect(fetches.reached.first == piece, "the first fetch left after one piece")
        let cached = try #require(cache.completeFile(for: item.cacheKey, length: total))
        #expect(try Data(contentsOf: cached) == file)
        #expect(source.noted.isEmpty)
    }

    @Test func fetchesAGapOnlyToTheHeldTail() async throws {
        let file = file(megabytes: 6)
        let total = Int64(file.count)
        let tail = 5 * megabyte
        let fetches = Fetches(file)
        let item = try item(fetches, length: file.count)
        let loader = try StreamLoader(item: item, cache: cache)
        var received = Data()
        let failure = await loader.run(source: source) { piece in
            received.append(piece)
            if Int64(received.count) == megabyte { loader.readPosition = tail + 10 }
        }
        #expect(failure == nil && received == file && loader.isComplete)
        #expect(fetches.asked == [0..<total, tail..<total, megabyte..<tail], "the gap alone, not the held tail")
        #expect(fetches.reached.first == megabyte, "the first fetch left at the seek")
        let cached = try #require(cache.completeFile(for: item.cacheKey, length: total))
        #expect(try Data(contentsOf: cached) == file)
        #expect(source.noted.isEmpty)
    }

    @Test func finishesConsumingFetchStreamAtRangeEndInsteadOfCancelling() async throws {
        let file = file(megabytes: 2)
        let probe = DrainProbe()
        let base = try AudioItem.fixture("song", length: file.count)
        let item = AudioItem(
            id: base.id, url: base.url, headers: [:], contentLength: base.contentLength, cacheKey: base.cacheKey, loudnessDB: 0,
            refresh: base.refresh,
            fetch: { range in
                let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
                let task = Task {
                    let end = min(range.upperBound, Int64(file.count))
                    var offset = range.lowerBound
                    while offset < end {
                        let next = min(offset + Fetches.piece, end)
                        continuation.yield(file.subdata(in: Int(offset)..<Int(next)))
                        offset = next
                    }
                    // Simulate SABR finishing its boundary segment and saving continuation after yielding `end`
                    try? await Task.sleep(for: .milliseconds(20))
                    if !Task.isCancelled {
                        probe.recordSaved()
                    }
                    continuation.finish()
                }
                continuation.onTermination = { termination in
                    if case .cancelled = termination {
                        probe.recordCancelled()
                    }
                    task.cancel()
                }
                return stream
            }
        )
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try FetchDriver(item: item, directory: directory, paced: true)
        await driver.setPaused(true)
        await driver.start(source: source)
        for _ in 0..<200 where probe.counts.saved == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await driver.available() == StreamLoader.initialRangeLength)
        let counts = probe.counts
        #expect(counts.saved == 1 && counts.cancelled == 0, "drains fetch stream cleanly so SABR saves its continuation")
        await driver.cancel()
        _ = await driver.finish()
    }

    @Test func demandFloorsFetchRangeInsteadOfThrashingSingleBytes() async throws {
        let file = file(megabytes: 4)
        let fetches = Fetches(file)
        let item = try item(fetches, length: file.count)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try FetchDriver(item: item, directory: directory, paced: true)
        await driver.setPaused(true)
        await driver.start(source: source)
        for _ in 0..<200 where await driver.available() < StreamLoader.initialRangeLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(fetches.asked == [0..<StreamLoader.initialRangeLength])

        // Demanding 1 byte past available must floor the fetch to the next paced range, never 1 byte
        await driver.demand(upTo: StreamLoader.initialRangeLength + 1)
        for _ in 0..<200 where await driver.available() < StreamLoader.secondRangeLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(
            fetches.asked == [
                0..<StreamLoader.initialRangeLength,
                StreamLoader.initialRangeLength..<StreamLoader.secondRangeLength,
            ]
        )

        // Past 1 MiB under upcomingCap, demanding 1 byte still fetches a full 1 MiB range
        await driver.setUpcomingCap(StreamLoader.upcomingLimit)
        await driver.setPaused(false)
        for _ in 0..<200 where await driver.available() < megabyte {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(20))
        await driver.demand(upTo: megabyte + 1)
        for _ in 0..<200 where await driver.available() < 2 * megabyte {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(fetches.asked.last == megabyte..<2 * megabyte)
        await driver.cancel()
        _ = await driver.finish()
    }

    @Test func updatePreservesWarmedFetchWhenFreshAlsoHasFetch() async throws {
        let file = file(megabytes: 1)
        let warmedFetch = Fetches(file)
        let replacementFetch = Fetches(file)
        let first = try item(warmedFetch, length: file.count)
        let freshWithFetch = AudioItem(
            id: first.id, url: first.url, headers: [:], contentLength: first.contentLength, cacheKey: first.cacheKey, loudnessDB: 0,
            refresh: first.refresh, fetch: replacementFetch.bytes
        )
        let loader = try StreamLoader(item: first, cache: cache)
        await loader.warm(source: source)
        loader.update(with: freshWithFetch)
        var received = Data()
        let failure = await loader.run(source: source) { received.append($0) }
        #expect(failure == nil && received == file && loader.isComplete)
        #expect(warmedFetch.asked == [0..<StreamLoader.warmLength, StreamLoader.warmLength..<Int64(file.count)])
        #expect(replacementFetch.asked.isEmpty, "warmed fetch is kept when fresh also carries a fetch")
        #expect(source.noted.isEmpty)
    }

    @Test func updateReplacesFetchWhenSwitchingBetweenFetchAndPlainSource() async throws {
        let file = file(megabytes: 1)
        let plainSource = RecordingByteSource(MemoryByteSource(files: ["song": file])) { $2 }
        let warmedFetch = Fetches(file)
        let fetchItem = try item(warmedFetch, length: file.count)
        let plainItem = AudioItem(
            id: fetchItem.id, url: fetchItem.url, headers: [:], contentLength: fetchItem.contentLength, cacheKey: fetchItem.cacheKey,
            loudnessDB: 0, refresh: fetchItem.refresh
        )
        let loader = try StreamLoader(item: fetchItem, cache: cache)
        await loader.warm(source: plainSource)
        loader.update(with: plainItem)
        var received = Data()
        let failure = await loader.run(source: plainSource) { received.append($0) }
        #expect(failure == nil && received == file && loader.isComplete)
        #expect(warmedFetch.asked == [0..<StreamLoader.warmLength])
        #expect(!plainSource.noted.isEmpty, "drops fetch when fresh resolves to a plain URL")

        let upgradedFetch = Fetches(file)
        let plainFirst = try AudioItem.fixture("song", length: file.count)
        let fetchFresh = AudioItem(
            id: plainFirst.id, url: plainFirst.url, headers: [:], contentLength: plainFirst.contentLength, cacheKey: plainFirst.cacheKey,
            loudnessDB: 0, refresh: plainFirst.refresh, fetch: upgradedFetch.bytes
        )
        let secondLoader = try StreamLoader(item: plainFirst, cache: cache)
        await secondLoader.warm(source: plainSource)
        secondLoader.update(with: fetchFresh)
        var secondReceived = Data()
        let secondFailure = await secondLoader.run(source: source) { secondReceived.append($0) }
        #expect(secondFailure == nil && secondReceived == file && secondLoader.isComplete)
        #expect(upgradedFetch.asked == [StreamLoader.warmLength..<Int64(file.count)], "adopts fresh fetch when none was warmed")
    }
}

private final class DrainProbe: Sendable {
    private let state = Mutex<(saved: Int, cancelled: Int)>((0, 0))

    var counts: (saved: Int, cancelled: Int) { state.withLock { $0 } }

    func recordSaved() { state.withLock { $0.saved += 1 } }
    func recordCancelled() { state.withLock { $0.cancelled += 1 } }
}

private actor FetchDriver {
    private let cache: AudioCache
    private let loader: StreamLoader
    private var task: Task<AudioFailure?, Never>?

    init(item: AudioItem, directory: URL, paced: Bool = true) throws {
        cache = AudioCache(.init(directory: directory, limit: 16 << 20))
        loader = try StreamLoader(item: item, cache: cache, paced: paced)
    }

    func start(source: any ByteSource, onBytes: @escaping @Sendable (Data) -> Void = { _ in }) {
        task = Task {
            await loader.run(source: source, onBytes: onBytes)
        }
    }

    func setPaused(_ paused: Bool) { loader.setPaused(paused) }
    func setUpcomingCap(_ cap: Int64?) { loader.setUpcomingCap(cap) }
    func demand(upTo byte: Int64) { loader.demand(upTo: byte) }
    func available() -> Int64 { loader.available }
    func cancel() { task?.cancel() }
    func finish() async -> AudioFailure? { await task?.value }
}
