import Foundation
import Synchronization
import Testing
@testable import YTMAudio

struct StreamLoaderTests {
    /// Pre-tiled repeating `(i * 31) mod 256` bytes shared across tests to avoid millions of `-Onone` map iterations
    private static let sharedPattern = makePattern(count: Int(6 * StreamLoader.rangeLength + 100))

    static func patternData(count: Int) -> Data {
        count <= sharedPattern.count ? sharedPattern.prefix(count) : makePattern(count: count)
    }

    private static func makePattern(count: Int) -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            let seedCount = min(256, count)
            for i in 0..<seedCount {
                base.storeBytes(of: UInt8(truncatingIfNeeded: i &* 31), toByteOffset: i, as: UInt8.self)
            }
            // Doubling copy fills megabytes in a handful of memory copies instead of a byte loop
            var filled = seedCount
            while filled < count {
                let step = min(filled, count - filled)
                (base + filled).copyMemory(from: UnsafeRawPointer(base), byteCount: step)
                filled += step
            }
        }
        return data
    }

    private let file = StreamLoaderTests.patternData(count: 10_000)
    private let tempDirectory: TempDirectory
    private let cache: AudioCache

    init() {
        let directory = TempDirectory()
        tempDirectory = directory
        cache = AudioCache(.init(directory: directory.url, limit: 1 << 20))
    }

    private func load(
        _ item: AudioItem,
        from source: any ByteSource,
        baseRetryDelay: Duration = StreamLoader.retryDelay
    ) async throws -> (StreamLoader, Data, AudioFailure?) {
        let loader = try StreamLoader(item: item, cache: cache, baseRetryDelay: baseRetryDelay)
        var received = Data()
        let failure = await loader.run(source: source) { received.append($0) }
        return (loader, received, failure)
    }

    @Test func resumesOnlyOnTheSameFile() throws {
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?expire=1&itag=251&clen=4171552&lmt=1700000000000000&n=a"))
        let fresh = "https://rr4.googlevideo.com/videoplayback?itag=251&n=b&lmt=1700000000000000&clen=4171552"
        func same(_ other: String) throws -> Bool { StreamLoader.sameFile(url, try #require(URL(string: other))) }
        #expect(try same(fresh), "another host and order, same file")
        #expect(try !same(fresh.replacingOccurrences(of: "itag=251", with: "itag=250")))
        #expect(try !same(fresh.replacingOccurrences(of: "clen=4171552", with: "clen=4171553")))
        #expect(try !same(fresh.replacingOccurrences(of: "lmt=1700000000000000", with: "lmt=1")), "re-encoded")
        let bare = try #require(URL(string: "https://a/251"))
        #expect(!StreamLoader.sameFile(bare, bare), "no format to go by")
    }

    @Test func carriesOnFromTheSameByteAtAFreshURL() async throws {
        let item = try AudioItem.fixture("song", length: file.count)
        let (loader, received, failure) = try await load(item, from: CutOffPartWay(files: ["song": file], after: 3_000))
        #expect(failure == nil && received == file && loader.isComplete)
        let cached = try #require(cache.completeFile(for: item.cacheKey, length: Int64(file.count)))
        #expect(try Data(contentsOf: cached) == file)
    }

    @Test func asksAFreshURLWithItsOwnClientsHeaders() async throws {
        let query = "itag=251&clen=\(file.count)&lmt=1&file=song"
        let stale = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?\(query)"))
        let fresh = try #require(URL(string: "https://rr2.googlevideo.com/videoplayback?\(query)&n=fresh"))
        let item = AudioItem(id: "x", url: stale, headers: ["User-Agent": "old"], contentLength: Int64(file.count),
                             cacheKey: "x-\(UUID())", loudnessDB: 0) { _ in
            (url: fresh, headers: ["User-Agent": "new"], fetch: nil)
        }
        let source = RecordingByteSource(CutOffPartWay(files: ["song": file], after: 3_000)) { _, headers, _ in headers["User-Agent"] ?? "" }
        let (_, received, failure) = try await load(item, from: source)
        #expect(failure == nil && received == file)
        #expect(source.noted == ["old", "new"], "the rest is asked for as the fresh URL's client")
    }

    @Test func givesUpWhenEveryURLIsRefused() async throws {
        let stale = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251&clen=10000&lmt=1"))
        let asked = Asked()
        let item = AudioItem(id: "x", url: stale, headers: [:], contentLength: 10_000, cacheKey: "x-\(UUID())", loudnessDB: 0) { again in
            asked.again.withLock { $0.append(again) }
            return (url: stale, headers: [:], fetch: nil)
        }
        let (loader, received, failure) = try await load(item, from: MemoryByteSource(files: [:], refuseFrom: 0))
        #expect(failure == .refused && received.isEmpty && !loader.isComplete)
        #expect(asked.again.withLock { $0 } == [false, true, true, true], "the same client once more, then the other two and the token path")
    }

    @Test func refusesAFreshURLForAnotherFile() async throws {
        let stale = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251&clen=10000&lmt=1"))
        let other = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251&clen=10000&lmt=2&n=fresh"))
        let item = AudioItem(id: "x", url: stale, headers: [:], contentLength: 10_000, cacheKey: "x-\(UUID())", loudnessDB: 0) { _ in
            (url: other, headers: [:], fetch: nil)
        }
        let (_, _, failure) = try await load(item, from: MemoryByteSource(files: [:], refuseFrom: 0))
        #expect(failure == .refused)
    }

    @Test func playsACachedFileWithNoNetwork() async throws {
        let item = try AudioItem.fixture("song", length: file.count)
        _ = try await load(item, from: MemoryByteSource(files: ["song": file]))
        let again = AudioItem(id: "again", url: item.url, headers: [:], contentLength: item.contentLength,
                              cacheKey: item.cacheKey, loudnessDB: 0, refresh: item.refresh)
        let (loader, received, failure) = try await load(again, from: MemoryByteSource(files: [:], refuseFrom: 0))
        #expect(failure == nil && received == file && loader.isComplete && loader.available == Int64(file.count))
    }

    @Test func fetchesTheReadPositionFirstAndHandsOnBytesInOrder() async throws {
        let megabyte = StreamLoader.rangeLength
        let file = Self.patternData(count: Int(5 * megabyte + 100))
        let item = try AudioItem.fixture("song", length: file.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file])) { $2 }
        // Past this suite's cap, which must not evict the file it has just finished.
        let loader = try StreamLoader(item: item, cache: cache)
        let seek = 3 * megabyte + 10
        loader.readPosition = seek
        var received = Data()
        var elsewhere = 0
        let failure = await loader.run(source: source) { received.append($0) } onElsewhere: {
            elsewhere += 1
        }
        let ranges = [seek..<4 * megabyte] + [4, 5, 0, 1, 2].map { $0 * megabyte..<min(($0 + 1) * megabyte, Int64(file.count)) }
            + [3 * megabyte..<seek]
        #expect(failure == nil && source.noted == ranges, "the read position on to the end, then the gap up to it")
        #expect(received == file && elsewhere > 0, "the bytes past the gap wait for it")
        let cached = try #require(cache.completeFile(for: item.cacheKey, length: Int64(file.count)))
        #expect(try Data(contentsOf: cached) == file)
    }

    @Test func leavesARangeTheReaderSeeksOutOf() async throws {
        let megabyte = StreamLoader.rangeLength
        let file = Self.patternData(count: Int(3 * megabyte + 100))
        let item = try AudioItem.fixture("song", length: file.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file])) { $2 }
        let loader = try StreamLoader(item: item, cache: cache)
        var received = Data()
        let failure = await loader.run(source: source) { piece in
            if received.isEmpty { loader.readPosition = 2 * megabyte + 10 }
            received.append(piece)
        }
        let piece = Int64(MemoryByteSource(files: [:]).piece)
        let ranges = [0..<megabyte, 2 * megabyte + 10..<3 * megabyte, 3 * megabyte..<3 * megabyte + 100,
                      piece..<megabyte, megabyte..<2 * megabyte, 2 * megabyte..<2 * megabyte + 10]
        #expect(failure == nil && source.noted == ranges, "on from the seek after one piece, then the rest of the first")
        #expect(received == file)
    }

    @Test func defersSpeculativeSecondRangeUntilAheadAfter() async throws {
        let megabyte = StreamLoader.rangeLength
        let file = Self.patternData(count: Int(3 * megabyte + 100))
        let item = try AudioItem.fixture("song", length: file.count)
        let piece = Int64(MemoryByteSource(files: [:]).piece)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file])) { $2 }
        let loader = try StreamLoader(item: item, cache: cache)
        var received = Data()
        var rangesAtThreshold: [Range<Int64>] = []
        var rangesJustPastThreshold: [Range<Int64>] = []
        let failure = await loader.run(source: source) { chunk in
            received.append(chunk)
            let count = Int64(received.count)
            if count == StreamLoader.aheadAfter {
                rangesAtThreshold = source.noted
            } else if count == StreamLoader.aheadAfter + piece {
                rangesJustPastThreshold = source.noted
            }
        }
        #expect(failure == nil && received == file && loader.isComplete)
        #expect(rangesAtThreshold == [0..<megabyte], "range 2 waits until aheadAfter has arrived")
        #expect(rangesJustPastThreshold == [0..<megabyte, megabyte..<2 * megabyte], "range 2 fires once aheadAfter arrives")
        #expect(source.noted == [0..<megabyte, megabyte..<2 * megabyte, 2 * megabyte..<3 * megabyte, 3 * megabyte..<3 * megabyte + 100])
    }

    @Test func startsSecondRangeAtOnceAfterAWarmUp() async throws {
        let megabyte = StreamLoader.rangeLength
        let file = Self.patternData(count: Int(2 * megabyte + 100))
        let item = try AudioItem.fixture("song", length: file.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file])) { $2 }
        let loader = try StreamLoader(item: item, cache: cache)
        await loader.warm(source: source)
        var firstChunkRanges: [Range<Int64>] = []
        let failure = await loader.run(source: source) { _ in
            if firstChunkRanges.isEmpty, source.noted.count > 1 {
                firstChunkRanges = source.noted
            }
        }
        #expect(failure == nil && loader.isComplete)
        #expect(firstChunkRanges == [0..<StreamLoader.warmLength, StreamLoader.warmLength..<megabyte, megabyte..<2 * megabyte])
    }

    @Test func loadsSmallFileUnderAheadAfterInOneRange() async throws {
        let small = Self.patternData(count: Int(StreamLoader.aheadAfter / 2))
        let item = try AudioItem.fixture("song", length: small.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": small])) { $2 }
        let (loader, received, failure) = try await load(item, from: source)
        #expect(failure == nil && received == small && loader.isComplete)
        #expect(source.noted == [0..<Int64(small.count)])
    }

    @Test func defersNonZeroColdStartAndFiresWarmGapFillImmediately() async throws {
        let megabyte = StreamLoader.rangeLength
        let file = Self.patternData(count: Int(4 * megabyte + 100))
        let item = try AudioItem.fixture("song", length: file.count)
        let piece = Int64(MemoryByteSource(files: [:]).piece)
        let thresholdPieces = Int(StreamLoader.aheadAfter / piece)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file])) { $2 }
        let loader = try StreamLoader(item: item, cache: cache)
        let seek = 2 * megabyte + 10
        loader.readPosition = seek
        var received = Data()
        var elsewhere = 0
        var rangesAtThreshold: [Range<Int64>] = []
        var rangesJustPastThreshold: [Range<Int64>] = []
        var rangesAtFirstGapByte: [Range<Int64>] = []
        let failure = await loader.run(source: source) { chunk in
            if rangesAtFirstGapByte.isEmpty { rangesAtFirstGapByte = source.noted }
            received.append(chunk)
        } onElsewhere: {
            elsewhere += 1
            if elsewhere == thresholdPieces {
                rangesAtThreshold = source.noted
            } else if elsewhere == thresholdPieces + 1 {
                rangesJustPastThreshold = source.noted
            }
        }
        #expect(failure == nil && received == file && loader.isComplete)
        #expect(rangesAtThreshold == [seek..<3 * megabyte], "non-zero cold start still waits for aheadAfter")
        #expect(rangesJustPastThreshold == [seek..<3 * megabyte, 3 * megabyte..<4 * megabyte])
        #expect(
            rangesAtFirstGapByte.contains(megabyte..<2 * megabyte),
            "gap fill from 0 starts its next range right away once the connection is warm"
        )
    }

    @Test func keepsTheFileItPlaysPastTheCap() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AudioCache(.init(directory: directory, limit: 15_000))
        let source = MemoryByteSource(files: ["a": file, "b": file, "c": file])
        let (a, b, c) = try (AudioItem.fixture("a", length: file.count), AudioItem.fixture("b", length: file.count),
                             AudioItem.fixture("c", length: file.count))
        var playing: StreamLoader? = try StreamLoader(item: a, cache: cache)
        _ = await playing?.run(source: source)
        _ = try await StreamLoader(item: b, cache: cache).run(source: source)
        #expect(cache.completeFile(for: a.cacheKey, length: Int64(file.count)) != nil, "still playing")
        playing = nil
        _ = try await StreamLoader(item: c, cache: cache).run(source: source)
        #expect(cache.completeFile(for: a.cacheKey, length: Int64(file.count)) == nil)
    }

    @Test func rangesEndOnAMegabyte() {
        #expect(StreamLoader.rangeEnd(from: 65_536, total: 4_171_552) == 1_048_576, "the range after a warm-up")
        #expect(StreamLoader.rangeEnd(from: 1_048_576, total: 4_171_552) == 2_097_152)
        #expect(StreamLoader.rangeEnd(from: 4_000_000, total: 4_171_552) == 4_171_552)
        #expect(StreamLoader.rangeEnd(from: 0, total: 0) == .max, "of unknown length")
        #expect(StreamLoader.rangeEnd(from: .max - 100, total: .max) == .max)
    }

    @Test func retriesADroppedConnectionUntilItHasBeenGoneAWhile() {
        #expect(StreamLoader.rideOutDelay(drops: 0, failingFor: .zero) == StreamLoader.retryDelay)
        #expect(StreamLoader.rideOutDelay(drops: 1, failingFor: .seconds(1)) == StreamLoader.retryDelay * 2)
        #expect(StreamLoader.rideOutDelay(drops: 40, failingFor: .seconds(30)) == StreamLoader.maxRetryDelay, "capped")
        #expect(StreamLoader.rideOutDelay(drops: 0, failingFor: StreamLoader.rideOut) == nil, "given up")
    }

    @Test func tellsLostConnectionsFromOtherErrors() {
        #expect(StreamLoader.isConnection(URLError(.networkConnectionLost)))
        #expect(StreamLoader.isConnection(URLError(.notConnectedToInternet)))
        #expect(!StreamLoader.isConnection(URLError(.cancelled)))
        #expect(!StreamLoader.isConnection(ByteSourceError.status(503)), "an answer, not a lost connection")
        #expect(!StreamLoader.isConnection(ByteSourceError.refused))
        #expect(!StreamLoader.isConnection(ByteSourceError.empty))
    }

    @Test func movesToTheSecondHostYouTubeNamesOnce() throws {
        let url = "https://rr1---sn-aa1.googlevideo.com/videoplayback?itag=251&mn=sn-aa1%2Csn-bb2&fvip=4"
        func second(_ url: String) throws -> String? { StreamLoader.secondHost(try #require(URL(string: url)))?.absoluteString }
        let moved = try #require(try second(url))
        #expect(moved == "https://rr4---sn-bb2.googlevideo.com/videoplayback?itag=251&mn=sn-aa1%2Csn-bb2&fvip=4")
        #expect(try second(moved) == nil, "already there, so no bounce")
        #expect(
            try second(url.replacingOccurrences(of: "%2C", with: ",")) == moved.replacingOccurrences(of: "%2C", with: ","),
            "a plain comma"
        )
        for (from, to, why) in [
            ("&mn=sn-aa1%2Csn-bb2", "", "no mn"),
            ("&fvip=4", "", "no fvip"),
            ("%2Csn-bb2", "", "one name"),
            ("fvip=4", "fvip=x", "fvip not a number"),
            ("sn-bb2", "sn-b.evil.com/", "a name that isn't one"),
            ("sn-bb2", "bb2", "not a server name"),
            ("rr1---sn-aa1.googlevideo.com", "example.com", "not googlevideo"),
        ] {
            #expect(try second(url.replacingOccurrences(of: from, with: to)) == nil, "\(why)")
        }
    }

    @Test(arguments: [Int64(0), 3_000])
    func leavesAHostThatStopsAnsweringForItsSecond(after: Int64) async throws {
        let query = "itag=251&clen=\(file.count)&lmt=1&file=song&mn=sn-aa1%2Csn-bb2&fvip=4"
        let url = try #require(URL(string: "https://rr1---sn-aa1.googlevideo.com/videoplayback?\(query)"))
        let item = AudioItem(id: "x", url: url, headers: [:], contentLength: Int64(file.count), cacheKey: "x-\(UUID())", loudnessDB: 0) { _ in
            (url: url, headers: [:], fetch: nil)
        }
        let dead = "rr1---sn-aa1.googlevideo.com"
        let cut = CutOffPartWay(files: ["song": file], after: after, error: URLError(.cannotConnectToHost)) { $0.host() == dead }
        let source = RecordingByteSource(cut) { url, _, _ in url.host() ?? "" }
        let (_, received, failure) = try await load(item, from: source, baseRetryDelay: .zero)
        #expect(failure == nil && received == file)
        let asked = after == 0 ? [dead] : [dead, dead]
        #expect(source.noted == asked + ["rr4---sn-bb2.googlevideo.com"], "a drop after some bytes rides out first")
    }

    @Test func givesUpAtOnceOnAWholeFileForARange() async throws {
        let item = try AudioItem.fixture("song", length: file.count)
        let started = ContinuousClock.now
        let (_, _, failure) = try await load(item, from: WholeFileOnly())
        #expect(failure == .download)
        #expect(ContinuousClock.now - started < StreamLoader.retryDelay, "no retries")
    }

    @Test func carriesOnOnceTheConnectionIsBack() async throws {
        let item = try AudioItem.fixture("song", length: file.count)
        let (_, received, failure) = try await load(item, from: DroppingOnce(file: file), baseRetryDelay: .zero)
        #expect(failure == nil && received == file)
    }

    @Test(arguments: [10_000, 200_000]) func warmsOnlyTheStartOfAWholeFileAnswer(length: Int) async throws {
        let whole = Data(count: 200_000)
        let item = try AudioItem.fixture("song", length: length)
        let loader = try StreamLoader(item: item, cache: cache)
        await loader.warm(source: IgnoringRanges(file: whole))
        #expect(loader.available == min(Int64(length), StreamLoader.warmLength))
    }

    @Test func pacedRangesTakeTheStartCushionWithoutCrossingTheFirstMegabyte() {
        let total: Int64 = 4_171_552
        let paused = StreamLoader.initialRangeLength
        let playing = StreamLoader.secondRangeLength
        let upcoming = StreamLoader.upcomingLimit
        for start in [0, StreamLoader.warmLength] {
            #expect(StreamLoader.rangeEnd(from: start, total: total, allowed: paused) == paused)
            #expect(StreamLoader.rangeEnd(from: start, total: total, allowed: playing) == playing)
            #expect(StreamLoader.rangeEnd(from: start, total: total, allowed: upcoming) == playing)
        }
        #expect(StreamLoader.rangeEnd(from: paused, total: total, allowed: playing) == playing)
        #expect(StreamLoader.rangeEnd(from: playing, total: total, allowed: upcoming) == StreamLoader.rangeLength)
        #expect(StreamLoader.rangeEnd(from: StreamLoader.rangeLength, total: total, allowed: total) == 2 * StreamLoader.rangeLength)
        #expect(StreamLoader.rangeEnd(from: 0, total: 100_000, allowed: playing) == 100_000)
    }

    @Test func pacedLoaderStopsWhilePausedAndResumesWhenUnpaused() async throws {
        let megabyte = StreamLoader.rangeLength
        let large = Self.patternData(count: Int(4 * megabyte))
        let item = try AudioItem.fixture("song", length: large.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": large])) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        await driver.setPaused(true)
        let arrived = Mutex<Int64>(0)
        await driver.start(source: source) { chunk in
            arrived.withLock { $0 += Int64(chunk.count) }
        }
        // Let any speculative request fire if it mistakenly would
        try await waitSettled(settle: .milliseconds(30)) { arrived.withLock { $0 } >= StreamLoader.initialRangeLength }
        #expect(source.noted == [0..<StreamLoader.initialRangeLength], "paused stops at 256 KiB with no speculative range")
        #expect(arrived.withLock { $0 } == StreamLoader.initialRangeLength)

        await driver.setPaused(false)
        try await waitSettled(settle: .milliseconds(30)) { arrived.withLock { $0 } >= StreamLoader.secondRangeLength }
        #expect(
            source.noted == [
                0..<StreamLoader.initialRangeLength,
                StreamLoader.initialRangeLength..<StreamLoader.secondRangeLength,
            ],
            "unpausing at t=0 stops at the 512 KiB start cushion so early skips waste little"
        )
        await driver.setPlaybackByte(StreamLoader.startThreshold)
        let failure = await driver.finish()
        let complete = await driver.isComplete()
        #expect(
            source.noted == [
                0..<StreamLoader.initialRangeLength,
                StreamLoader.initialRangeLength..<StreamLoader.secondRangeLength,
                StreamLoader.secondRangeLength..<megabyte,
                megabyte..<2 * megabyte,
                2 * megabyte..<3 * megabyte,
                3 * megabyte..<4 * megabyte,
            ],
            "past the start threshold, burst pacing takes the rest of a 4 MiB song in one burst"
        )
        #expect(failure == nil && complete && arrived.withLock { $0 } == Int64(large.count))
    }

    @Test func pacedLoaderRespectsUpcomingCapUntilPromotedAndRespondsToDemand() async throws {
        let megabyte = StreamLoader.rangeLength
        let large = Self.patternData(count: Int(3 * megabyte))
        let item = try AudioItem.fixture("song", length: large.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": large])) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        await driver.setUpcomingCap(StreamLoader.upcomingLimit)
        let arrived = Mutex<Int64>(0)
        await driver.start(source: source) { chunk in
            arrived.withLock { $0 += Int64(chunk.count) }
        }
        try await waitSettled(settle: .milliseconds(30)) { arrived.withLock { $0 } >= megabyte }
        #expect(
            source.noted == [
                0..<StreamLoader.secondRangeLength,
                StreamLoader.secondRangeLength..<megabyte,
            ],
            "upcoming cap stops cleanly at 1 MiB without speculative range past it"
        )
        // Demand wakes the loader past the upcoming cap immediately
        await driver.demand(upTo: megabyte + 1)
        try await waitSettled(settle: .milliseconds(30)) { arrived.withLock { $0 } >= 2 * megabyte }
        #expect(source.noted.count == 3 && source.noted.last == megabyte..<2 * megabyte)
        // Promote from upcoming and cross startThreshold so burst pacing finishes the rest
        await driver.setUpcomingCap(nil)
        await driver.setPlaybackByte(StreamLoader.startThreshold)
        let failure = await driver.finish()
        let complete = await driver.isComplete()
        #expect(failure == nil && complete && source.noted.last == 2 * megabyte..<3 * megabyte)
    }

    @Test func longFileSeekFetchesThePrefixOnlyOnceTheTailIsHeldThenCaches() async throws {
        let megabyte = StreamLoader.rangeLength
        let total = 14 * megabyte
        let large = Data(count: Int(total))
        let item = try AudioItem.fixture("podcast", length: Int(total))
        let source = RecordingByteSource(MemoryByteSource(files: ["podcast": large], piece: 65_536)) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        await driver.setReadPosition(3 * megabyte)
        await driver.setPlaybackByte(3 * megabyte)
        await driver.start(source: source)
        for _ in 0..<2_000 {
            guard await driver.runEnd(from: 3 * megabyte) < 8 * megabyte else { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        // The loader runs on the driver's actor, so by now it has asked for anything it would before parking
        let blocks = { (range: Range<Int64>) in range.map { $0 * megabyte..<($0 + 1) * megabyte } }
        #expect(source.noted == blocks(3..<8), "a refill to the next mark past the seek, the prefix left for a skip to save")
        #expect(await driver.available() == 0)

        // The refill reaching the end takes the prefix after it, so the file completes and is cached
        await driver.setPlaybackByte(9 * megabyte)
        let failure = await driver.finish()
        let second = StreamLoader.secondRangeLength
        let prefix = [0..<second, second..<megabyte] + blocks(1..<3)
        #expect(source.noted == blocks(3..<14) + prefix)
        let complete = await driver.isComplete()
        #expect(failure == nil && complete)
        #expect(await driver.completeFile(for: item.cacheKey, length: total) != nil, "committed to the cache")
    }

    @Test func playbackRefillsInBurstsOncePastStartThreshold() {
        let megabyte = StreamLoader.rangeLength
        let pace = StreamLoader.Pace(paced: true, total: 40 * megabyte)
        // Early-skip protection holds at 512 KiB below startThreshold
        for byte: Int64 in [0, 128 << 10, StreamLoader.startThreshold - 1] {
            pace.setPlaybackByte(byte)
            #expect(pace.allowedEnd() == 512 << 10, "at \(byte)")
        }
        // Past startThreshold, burst pacing kicks in straight away without a linear cliff
        for byte: Int64 in [StreamLoader.startThreshold, 512 << 10, megabyte, 2 * megabyte, 2_560 << 10 - 1] {
            pace.setPlaybackByte(byte)
            #expect(pace.allowedEnd() == 4 * megabyte, "quiet until read-ahead runs down to 1.5 MiB at \(byte)")
        }
        pace.setPlaybackByte(2_560 << 10)
        #expect(pace.allowedEnd() == 8 * megabyte, "then one burst to the next 4 MiB mark")

        pace.setReadPosition(30 * megabyte)
        #expect(pace.allowedEnd() == 32 * megabyte, "a deep seek refills to the next mark, not the end")
        pace.setReadPosition(36 * megabyte)
        #expect(pace.allowedEnd() == 40 * megabyte, "a refill that would leave less than another takes the end")
        pace.setReadPosition(0)
        pace.setPlaybackByte(megabyte)
        #expect(pace.allowedEnd() == 4 * megabyte, "a seek back keeps no far mark")

        pace.setPaused(true)
        #expect(pace.allowedEnd() == megabyte + StreamLoader.pauseCushion, "paused as before")
        pace.setPaused(false)
        pace.setUpcomingCap(StreamLoader.upcomingLimit)
        #expect(pace.allowedEnd() == StreamLoader.upcomingLimit, "a queued next track as before")
    }

    @Test func aSettledSongWakesTheRadioOnceOrTwice() {
        // Four minutes at 128 and 256 kbps finish in two wakes, ten minutes at 256 takes five
        let low = wakes(total: 3_840_000)
        #expect(low.all == 2 && low.bursts == 1, "start cushion plus one burst takes the whole song")
        let high = wakes(total: 7_680_000)
        #expect(high.all == 2 && high.bursts == 1, "songs up to 8 MiB finish in two bursts instead of four or five")
        let long = wakes(total: 19_200_000)
        #expect(long.all == 5 && long.bursts == 4)
    }

    /// Requests a paced loader starts playing a file through, and how many of them come past `startThreshold`
    private func wakes(total: Int64) -> (all: Int, bursts: Int) {
        let pace = StreamLoader.Pace(paced: true, total: total)
        var held: Int64 = 0
        var counts = (all: 0, bursts: 0)
        for byte in stride(from: Int64(0), to: total, by: 4 << 10) {
            pace.setPlaybackByte(byte)
            let allowed = pace.allowedEnd()
            guard held < total, held < allowed else { continue }
            counts.all += 1
            if byte >= StreamLoader.startThreshold { counts.bursts += 1 }
            while held < total, held < allowed {
                held = StreamLoader.rangeEnd(from: held, total: total, allowed: allowed)
            }
        }
        return counts
    }

    private func pacedFixture(
        megabytes: Int64, piece: Int = 65_536
    ) throws -> (data: Data, source: RecordingByteSource<Range<Int64>>, driver: LoaderDriver) {
        let large = Self.patternData(count: Int(megabytes * StreamLoader.rangeLength))
        let item = try AudioItem.fixture("song", length: large.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": large], piece: piece)) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        return (large, source, driver)
    }

    @Test func pausedShortFileSeekNearEndDoesNotBackfillPrefix() async throws {
        let megabyte = StreamLoader.rangeLength
        let total = 4 * megabyte
        let (_, source, driver) = try pacedFixture(megabytes: 4)
        await driver.setPaused(true)
        let seek = 3 * megabyte + 50_000
        await driver.setReadPosition(seek)
        await driver.start(source: source)
        try await waitSettled { await driver.runEnd(from: seek) >= total }
        #expect(source.noted == [seek..<total], "paused seek downloads on from its byte without backfilling prefix")
        #expect(await driver.available() == 0)

        await driver.setPaused(false)
        let failure = await driver.finish()
        let complete = await driver.isComplete()
        #expect(failure == nil && complete)
    }

    @Test func coldStartPlaybackBelowThresholdHoldsAtSecondRangeLength() async throws {
        let megabyte = StreamLoader.rangeLength
        let (_, source, driver) = try pacedFixture(megabytes: 4)
        // Simulates PlaybackEngine.fill() decoding the first 3.5 s while playbackByte is still below startThreshold
        await driver.setPlaybackByte(128 << 10)
        await driver.start(source: source)
        try await waitSettled { await driver.available() >= StreamLoader.secondRangeLength }
        #expect(
            source.noted == [0..<StreamLoader.secondRangeLength],
            "cold-start playback below startThreshold caps at 512 KiB instead of overshooting to 1 MiB"
        )
        #expect(await driver.available() == StreamLoader.secondRangeLength)

        // Explicit demand still overrides the cold-start cap
        await driver.demand(upTo: StreamLoader.secondRangeLength + 1)
        try await waitSettled { await driver.available() >= megabyte }
        #expect(await driver.available() == megabyte)
        await driver.cancel()
        _ = await driver.finish()
    }

    @Test func pausedStartBelowInitialRangeHoldsAtPauseCushion() async throws {
        let (_, source, driver) = try pacedFixture(megabytes: 4)
        await driver.setPaused(true)
        // Simulates one decoded buffer while paused
        await driver.setPlaybackByte(64 << 10)
        await driver.start(source: source)
        try await waitSettled { await driver.available() >= StreamLoader.initialRangeLength }
        #expect(
            source.noted == [0..<StreamLoader.initialRangeLength],
            "paused start below initialRangeLength holds at 256 KiB instead of downloading 512 KiB"
        )
        #expect(await driver.available() == StreamLoader.initialRangeLength)

        // Explicit demand still wakes past the paused cap
        await driver.demand(upTo: StreamLoader.initialRangeLength + 1)
        try await waitSettled { await driver.available() >= StreamLoader.secondRangeLength }
        #expect(await driver.available() == StreamLoader.secondRangeLength)
        await driver.cancel()
        _ = await driver.finish()
    }

    @Test func pauseBeforeTheSecondRangeArrivesWaitsWithoutARetry() async throws {
        let initial = StreamLoader.initialRangeLength
        let second = StreamLoader.secondRangeLength
        let large = Self.patternData(count: Int(4 * StreamLoader.rangeLength))
        let item = try AudioItem.fixture("song", length: large.count)
        let source = GatedByteSource(file: large, gated: initial)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        // An hour's retry wait, so any retry would hang here and miss the second range
        let driver = try LoaderDriver(item: item, directory: directory, paced: true, baseRetryDelay: .seconds(3600))
        await driver.setPaused(true)
        await driver.start(source: source)
        try await waitSettled { await driver.available() >= initial }
        await driver.setPaused(false)
        try await waitSettled { source.ranges.count >= 2 }
        // Paused again before the held range's first byte lands, which cuts it to nothing
        await driver.setPaused(true)
        source.open()
        try await Task.sleep(for: .milliseconds(50))
        await driver.setPaused(false)
        try await waitSettled(settle: .zero) { await driver.available() >= second }
        #expect(await driver.available() >= second, "picks up at once rather than after a retry")
        #expect(source.ranges == [0..<initial, initial..<second, initial..<second])
        await driver.cancel()
        _ = await driver.finish()
    }

    @Test func paceWaitDoesNotWakeOnPlaybackUpdatesBelowThreshold() async throws {
        let pace = StreamLoader.Pace(paced: true)
        let checks = Mutex(0)
        let finished = Mutex(false)
        let waiter = Task {
            await pace.wait { state in
                checks.withLock { $0 += 1 }
                return state.shouldWait(for: StreamLoader.secondRangeLength)
            }
            finished.withLock { $0 = true }
        }
        for _ in 0..<1_000 {
            guard checks.withLock({ $0 }) < 2 else { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let initialChecks = checks.withLock { $0 }
        #expect(initialChecks == 2 && !finished.withLock { $0 })

        let updates = 8
        for step in 1...updates {
            pace.setPlaybackByte(Int64(step) * (16 << 10))
            try await Task.sleep(for: .milliseconds(2))
        }
        try await Task.sleep(for: .milliseconds(20))
        // Each update checks the predicate once in place without resuming or re-entering `wait`
        #expect(checks.withLock { $0 } == initialChecks + updates, "no spurious wakeups while below threshold")
        #expect(!finished.withLock { $0 })

        pace.setPlaybackByte(StreamLoader.startThreshold)
        await waiter.value
        #expect(finished.withLock { $0 }, "wakes once playback crosses threshold")

        // Cancellation still wakes a parked wait unconditionally
        let parkedChecks = Mutex(0)
        let parked = Task {
            await pace.wait { _ in
                parkedChecks.withLock { $0 += 1 }
                return true
            }
        }
        for _ in 0..<1_000 {
            guard parkedChecks.withLock({ $0 }) < 2 else { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        parked.cancel()
        await parked.value
    }

    private func runRedirectFallback(
        edgeError: any Error & Sendable
    ) async throws -> (hosts: [String], refreshes: Int) {
        let megabyte = StreamLoader.rangeLength
        let large = Self.patternData(count: Int(3 * megabyte))
        let query = "itag=251&clen=\(large.count)&lmt=1&mn=sn-aa1%2Csn-bb2&fvip=4"
        let origin = try #require(URL(string: "https://rr1---sn-aa1.googlevideo.com/videoplayback?\(query)"))
        let edge = try #require(URL(string: "https://rr3---sn-cc3.googlevideo.com/videoplayback?\(query)&cms_redirect=yes"))
        let refreshes = Mutex(0)
        let item = AudioItem(
            id: "x", url: origin, headers: [:], contentLength: Int64(large.count), cacheKey: "x-\(UUID())", loudnessDB: 0
        ) { _ in
            refreshes.withLock { $0 += 1 }
            return (url: origin, headers: [:], fetch: nil)
        }
        let source = RedirectingByteSource(
            file: large, origin: origin, edge: edge,
            failEdgeAt: 2 * megabyte, error: edgeError
        )
        let (loader, received, failure) = try await load(item, from: source, baseRetryDelay: .zero)
        #expect(failure == nil && received == large && loader.isComplete)
        return (source.hosts, refreshes.withLock(\.self))
    }

    @Test func cachesRedirectTargetForLaterRangesAndFallsBackToOriginOnce() async throws {
        // First range follows the redirect to edge, range 2 goes straight there, range 3 drops back to origin
        let refused = try await runRedirectFallback(edgeError: ByteSourceError.refused)
        #expect(refused.refreshes == 0, "falling back to origin avoided a URL refresh")
        #expect(
            refused.hosts == [
                "rr1---sn-aa1.googlevideo.com",
                "rr3---sn-cc3.googlevideo.com",
                "rr3---sn-cc3.googlevideo.com",
                "rr1---sn-aa1.googlevideo.com",
            ],
            "range 2 skips the 302, range 3 falls back to origin once"
        )

        // Same fallback applies on a connection drop before trying secondHost
        let dropped = try await runRedirectFallback(edgeError: URLError(.cannotConnectToHost))
        #expect(dropped.hosts.last == "rr1---sn-aa1.googlevideo.com", "falls back to origin before secondHost")
    }

    @Test(arguments: [ByteSourceError.status(404), .status(410), .status(503), .empty])
    func cachedRedirectFallsBackToOriginOnAnyEdgeError(_ edgeError: ByteSourceError) async throws {
        let result = try await runRedirectFallback(edgeError: edgeError)
        #expect(result.refreshes == 0)
        #expect(
            result.hosts == [
                "rr1---sn-aa1.googlevideo.com",
                "rr3---sn-cc3.googlevideo.com",
                "rr3---sn-cc3.googlevideo.com",
                "rr1---sn-aa1.googlevideo.com",
            ]
        )
    }

    @Test func failedWarmRedirectDoesNotPoisonRun() async throws {
        let query = "itag=251&clen=\(file.count)&lmt=1"
        let origin = try #require(URL(string: "https://rr1---sn-aa1.googlevideo.com/videoplayback?\(query)"))
        let badEdge = try #require(URL(string: "https://rr9---sn-bad.googlevideo.com/videoplayback?\(query)&cms_redirect=yes"))
        let item = AudioItem(
            id: "x", url: origin, headers: [:], contentLength: Int64(file.count), cacheKey: "x-\(UUID())", loudnessDB: 0
        ) { _ in (url: origin, headers: [:], fetch: nil) }
        let source = FailingWarmRedirectByteSource(file: file, badEdge: badEdge)
        let loader = try StreamLoader(item: item, cache: cache, baseRetryDelay: .zero)
        await loader.warm(source: source)
        #expect(loader.available == 0)

        var received = Data()
        let failure = await loader.run(source: source) { received.append($0) }
        #expect(failure == nil && received == file && loader.isComplete)
        #expect(source.hosts == ["rr1---sn-aa1.googlevideo.com", "rr1---sn-aa1.googlevideo.com"])
    }
}

/// Reports a redirect then fails on the first call, serving the file on later calls to verify `warm` doesn't poison `url`
private final class FailingWarmRedirectByteSource: ByteSource {
    private let file: Data
    private let badEdge: URL
    private let state = Mutex<(hosts: [String], failedOnce: Bool)>(([], false))

    init(file: Data, badEdge: URL) {
        self.file = file
        self.badEdge = badEdge
    }

    var hosts: [String] { state.withLock(\.hosts) }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        bytes(of: url, headers: headers, range: range, cheapOnly: false, pinned: nil, onRedirect: nil)
    }

    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, cheapOnly: Bool, pinned: AudioItem.Pinned?,
        onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error> {
        let shouldFail = state.withLock { state -> Bool in
            state.hosts.append(url.host() ?? "")
            if !state.failedOnce {
                state.failedOnce = true
                return true
            }
            return false
        }
        if shouldFail {
            onRedirect?(badEdge)
            return AsyncThrowingStream { $0.finish(throwing: ByteSourceError.status(503)) }
        }
        return MemoryByteSource(files: ["videoplayback": file], piece: 65_536).bytes(of: url, headers: headers, range: range)
    }
}

/// Polls until `reached`, then leaves `settle` for any erroneous extra request to fire before asserting
func waitSettled(settle: Duration = .milliseconds(15), _ reached: () async -> Bool) async throws {
    for _ in 0..<2_000 {
        guard await !reached() else { break }
        try await Task.sleep(for: .milliseconds(1))
    }
    try await Task.sleep(for: settle)
}

/// Removes a test's temporary cache directory when the suite instance finishes
final class TempDirectory: Sendable {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Answers any range with the whole file, as a server ignoring ranges does.
private struct IgnoringRanges: ByteSource {
    let file: Data

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        MemoryByteSource(files: ["song": file]).bytes(of: url, headers: headers, range: 0..<Int64(file.count))
    }
}

/// Every range answered whole, as `RangeDelegate` reports a 200
private struct WholeFileOnly: ByteSource {
    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { $0.finish(throwing: ByteSourceError.notPartial) }
    }
}

/// Whether each refresh was told the last fresh URL was refused too.
private final class Asked: Sendable {
    let again = Mutex<[Bool]>([])
}

/// Loses the connection on the first request, then serves the file.
private final class DroppingOnce: ByteSource {
    private let file: Data
    private let dropped = Mutex(false)

    init(file: Data) {
        self.file = file
    }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let first = dropped.withLock { dropped in
            defer { dropped = true }
            return !dropped
        }
        if first {
            return AsyncThrowingStream { $0.finish(throwing: URLError(.networkConnectionLost)) }
        }
        return MemoryByteSource(files: ["song": file]).bytes(of: url, headers: headers, range: range)
    }
}

/// Fails the URLs it cuts with `error` at byte `after`, by default a stale URL refused as googlevideo sometimes does
/// once the first megabyte or so has come, a fresh URL serving it all
private struct CutOffPartWay: ByteSource {
    let files: [String: Data]
    let after: Int64
    var error: any Error & Sendable = ByteSourceError.refused
    var cuts: @Sendable (URL) -> Bool = { !$0.absoluteString.contains("fresh") }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let served = MemoryByteSource(files: files, piece: 1_000).bytes(of: url, headers: headers, range: range)
        guard cuts(url) else { return served }
        return AsyncThrowingStream { continuation in
            let task = Task {
                var offset = range.lowerBound
                do {
                    for try await data in served {
                        guard offset + Int64(data.count) <= after else { throw error }
                        continuation.yield(data)
                        offset += Int64(data.count)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Reports a redirect on the first origin request and fails the redirected edge once at `failEdgeAt`
private final class RedirectingByteSource: ByteSource {
    private let file: Data
    private let origin: URL
    private let edge: URL
    private let failEdgeAt: Int64
    private let error: any Error & Sendable
    private let state = Mutex<(hosts: [String], redirectedOnce: Bool, failedOnce: Bool)>(([], false, false))

    init(file: Data, origin: URL, edge: URL, failEdgeAt: Int64, error: any Error & Sendable) {
        self.file = file
        self.origin = origin
        self.edge = edge
        self.failEdgeAt = failEdgeAt
        self.error = error
    }

    var hosts: [String] { state.withLock(\.hosts) }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        bytes(of: url, headers: headers, range: range, cheapOnly: false, pinned: nil, onRedirect: nil)
    }

    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, cheapOnly: Bool, pinned: AudioItem.Pinned?,
        onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error> {
        let action: (notifyRedirect: Bool, fail: Bool) = state.withLock { state in
            state.hosts.append(url.host() ?? "")
            if url == origin, !state.redirectedOnce {
                state.redirectedOnce = true
                return (true, false)
            }
            if url == edge, range.lowerBound == failEdgeAt, !state.failedOnce {
                state.failedOnce = true
                return (false, true)
            }
            return (false, false)
        }
        if action.fail {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        if action.notifyRedirect {
            onRedirect?(edge)
        }
        return MemoryByteSource(files: ["videoplayback": file], piece: 65_536).bytes(of: url, headers: headers, range: range)
    }
}
