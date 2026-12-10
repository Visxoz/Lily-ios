import Foundation
import Synchronization
import Testing
@testable import YTMAudio

struct StreamLoaderTests {
    private let file = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    private let cache = AudioCache(.init(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), limit: 1 << 20))

    private func load(_ item: AudioItem, from source: any ByteSource) async throws -> (StreamLoader, Data, AudioFailure?) {
        let loader = try StreamLoader(item: item, cache: cache)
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
        #expect(asked.again.withLock { $0 } == [false, true, true], "the same client once more, then the token path and the other")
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
        let file = Data((0..<Int(5 * megabyte + 100)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let item = try AudioItem.fixture("song", length: file.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file])) { $2 }
        // Past this suite's cap, which must not evict the file it has just finished.
        let loader = try StreamLoader(item: item, cache: cache)
        loader.readPosition = 3 * megabyte + 10
        var received = Data()
        var elsewhere = 0
        let failure = await loader.run(source: source) { received.append($0) } onElsewhere: {
            elsewhere += 1
        }
        let ranges = [3, 4, 5, 0, 1, 2].map { $0 * megabyte..<min(($0 + 1) * megabyte, Int64(file.count)) }
        #expect(failure == nil && source.noted == ranges, "the read position's block on to the end, then the gap")
        #expect(received == file && elsewhere > 0, "the bytes past the gap wait for it")
        let cached = try #require(cache.completeFile(for: item.cacheKey, length: Int64(file.count)))
        #expect(try Data(contentsOf: cached) == file)
    }

    @Test func leavesARangeTheReaderSeeksOutOf() async throws {
        let megabyte = StreamLoader.rangeLength
        let file = Data((0..<Int(3 * megabyte + 100)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let item = try AudioItem.fixture("song", length: file.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file])) { $2 }
        let loader = try StreamLoader(item: item, cache: cache)
        var received = Data()
        let failure = await loader.run(source: source) { piece in
            if received.isEmpty { loader.readPosition = 2 * megabyte + 10 }
            received.append(piece)
        }
        let piece = Int64(MemoryByteSource(files: [:]).piece)
        let ranges = [0..<megabyte, 2 * megabyte..<3 * megabyte, 3 * megabyte..<3 * megabyte + 100,
                      piece..<megabyte, megabyte..<2 * megabyte]
        #expect(failure == nil && source.noted == ranges, "the seek's block after one piece, then the rest of the first")
        #expect(received == file)
    }

    @Test func defersSpeculativeSecondRangeUntilAheadAfter() async throws {
        let megabyte = StreamLoader.rangeLength
        let file = Data((0..<Int(3 * megabyte + 100)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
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
        let file = Data((0..<Int(2 * megabyte + 100)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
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
        let small = Data((0..<Int(StreamLoader.aheadAfter / 2)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let item = try AudioItem.fixture("song", length: small.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": small])) { $2 }
        let (loader, received, failure) = try await load(item, from: source)
        #expect(failure == nil && received == small && loader.isComplete)
        #expect(source.noted == [0..<Int64(small.count)])
    }

    @Test func defersNonZeroColdStartAndFiresWarmGapFillImmediately() async throws {
        let megabyte = StreamLoader.rangeLength
        let file = Data((0..<Int(4 * megabyte + 100)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let item = try AudioItem.fixture("song", length: file.count)
        let piece = Int64(MemoryByteSource(files: [:]).piece)
        let thresholdPieces = Int(StreamLoader.aheadAfter / piece)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file])) { $2 }
        let loader = try StreamLoader(item: item, cache: cache)
        loader.readPosition = 2 * megabyte + 10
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
        #expect(rangesAtThreshold == [2 * megabyte..<3 * megabyte], "non-zero cold start still waits for aheadAfter")
        #expect(rangesJustPastThreshold == [2 * megabyte..<3 * megabyte, 3 * megabyte..<4 * megabyte])
        #expect(
            rangesAtFirstGapByte.contains(megabyte..<2 * megabyte),
            "gap fill from 0 starts its next range right away once the connection is warm"
        )
    }

    @Test func keepsTheFileItPlaysPastTheCap() async throws {
        let cache = AudioCache(.init(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), limit: 15_000))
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
        let (_, received, failure) = try await load(item, from: source)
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
        let (_, received, failure) = try await load(item, from: DroppingOnce(file: file))
        #expect(failure == nil && received == file)
    }

    @Test func warmsOnlyTheStartOfAWholeFileAnswer() async throws {
        let whole = Data(count: 200_000)
        let item = try AudioItem.fixture("song", length: whole.count)
        let loader = try StreamLoader(item: item, cache: cache)
        await loader.warm(source: IgnoringRanges(file: whole))
        #expect(loader.available == StreamLoader.warmLength)
    }

    @Test func pacedRangesStepUpToTheFirstMegabyte() {
        let total: Int64 = 4_171_552
        #expect(StreamLoader.rangeEnd(from: 0, total: total, paced: true) == StreamLoader.initialRangeLength)
        #expect(StreamLoader.rangeEnd(from: StreamLoader.warmLength, total: total, paced: true) == StreamLoader.initialRangeLength)
        #expect(StreamLoader.rangeEnd(from: StreamLoader.initialRangeLength, total: total, paced: true) == StreamLoader.secondRangeLength)
        #expect(StreamLoader.rangeEnd(from: StreamLoader.secondRangeLength, total: total, paced: true) == StreamLoader.rangeLength)
        #expect(StreamLoader.rangeEnd(from: StreamLoader.rangeLength, total: total, paced: true) == 2 * StreamLoader.rangeLength)
        #expect(StreamLoader.rangeEnd(from: 0, total: 100_000, paced: true) == 100_000)
    }

    @Test func pacedLoaderStopsWhilePausedAndResumesWhenUnpaused() async throws {
        let megabyte = StreamLoader.rangeLength
        let large = Data((0..<Int(4 * megabyte)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let item = try AudioItem.fixture("song", length: large.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": large])) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        await driver.setPaused(true)
        let arrived = Mutex<Int64>(0)
        await driver.start(source: source) { chunk in
            arrived.withLock { $0 += Int64(chunk.count) }
        }
        for _ in 0..<200 where arrived.withLock({ $0 }) < StreamLoader.initialRangeLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Let any speculative request fire if it mistakenly would
        try await Task.sleep(for: .milliseconds(30))
        #expect(source.noted == [0..<StreamLoader.initialRangeLength], "paused stops at 256 KiB with no speculative range")
        #expect(arrived.withLock { $0 } == StreamLoader.initialRangeLength)

        await driver.setPaused(false)
        for _ in 0..<200 where arrived.withLock({ $0 }) < StreamLoader.secondRangeLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(
            source.noted == [
                0..<StreamLoader.initialRangeLength,
                StreamLoader.initialRangeLength..<StreamLoader.secondRangeLength,
            ],
            "unpausing at t=0 stops at the 512 KiB start cushion so early skips waste little"
        )
        await driver.setPlaybackByte(StreamLoader.startThreshold)
        for _ in 0..<200 where arrived.withLock({ $0 }) < 2 * megabyte {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(
            source.noted == [
                0..<StreamLoader.initialRangeLength,
                StreamLoader.initialRangeLength..<StreamLoader.secondRangeLength,
                StreamLoader.secondRangeLength..<megabyte,
                megabyte..<2 * megabyte,
            ],
            "past the start threshold, widens to the 1.5 MiB cushion and pauses before 2 MiB"
        )
        await driver.setPlaybackByte(2 * megabyte + StreamLoader.initialRangeLength)
        let failure = await driver.finish()
        let complete = await driver.isComplete()
        #expect(failure == nil && complete && arrived.withLock { $0 } == Int64(large.count))
    }

    @Test func pacedLoaderRespectsUpcomingCapUntilPromotedAndRespondsToDemand() async throws {
        let megabyte = StreamLoader.rangeLength
        let large = Data((0..<Int(3 * megabyte)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let item = try AudioItem.fixture("song", length: large.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": large])) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        await driver.setUpcomingCap(StreamLoader.upcomingLimit)
        let arrived = Mutex<Int64>(0)
        await driver.start(source: source) { chunk in
            arrived.withLock { $0 += Int64(chunk.count) }
        }
        for _ in 0..<200 where arrived.withLock({ $0 }) < megabyte {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(
            source.noted == [
                0..<StreamLoader.initialRangeLength,
                StreamLoader.initialRangeLength..<StreamLoader.secondRangeLength,
                StreamLoader.secondRangeLength..<megabyte,
            ],
            "upcoming cap stops cleanly at 1 MiB without speculative range past it"
        )
        // Promote from upcoming and cross startThreshold so the full 1.5 MiB cushion opens
        await driver.setUpcomingCap(nil)
        await driver.setPlaybackByte(StreamLoader.startThreshold)
        for _ in 0..<200 where arrived.withLock({ $0 }) < 2 * megabyte {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(source.noted.count == 4 && source.noted.last == megabyte..<2 * megabyte)
        // Demand wakes the loader past the cushion immediately
        await driver.demand(upTo: 2 * megabyte + 1)
        let failure = await driver.finish()
        let complete = await driver.isComplete()
        #expect(failure == nil && complete && source.noted.last == 2 * megabyte..<3 * megabyte)
    }

    @Test func longFileSeekDoesNotWrapAroundToDownloadPrefix() async throws {
        let megabyte = StreamLoader.rangeLength
        let total = 14 * megabyte
        let large = Data(count: Int(total))
        let item = try AudioItem.fixture("podcast", length: Int(total))
        let source = RecordingByteSource(MemoryByteSource(files: ["podcast": large], piece: 65_536)) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        await driver.setReadPosition(3 * megabyte)
        await driver.setPlaybackByte(total)
        await driver.start(source: source)
        for _ in 0..<400 where source.noted.count < 11 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        let expected = (3..<14).map { Int64($0) * megabyte..<Int64($0 + 1) * megabyte }
        #expect(source.noted == expected, "downloads seek block to EOF without wrapping back to 0..<3 MiB")
        let complete = await driver.isComplete()
        let tailEnd = await driver.runEnd(from: 3 * megabyte)
        let cached = await driver.completeFile(for: item.cacheKey, length: total)
        #expect(!complete && tailEnd == total)
        #expect(cached == nil, "partial file is never committed to cache")
        await driver.cancel()
        _ = await driver.finish()
    }

    @Test func pausedShortFileSeekNearEndDoesNotBackfillPrefix() async throws {
        let megabyte = StreamLoader.rangeLength
        let total = 4 * megabyte
        let large = Data((0..<Int(total)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let item = try AudioItem.fixture("song", length: Int(total))
        let source = RecordingByteSource(MemoryByteSource(files: ["song": large], piece: 65_536)) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        await driver.setPaused(true)
        await driver.setReadPosition(3 * megabyte + 50_000)
        await driver.start(source: source)
        for _ in 0..<400 where await driver.runEnd(from: 3 * megabyte) < total {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(source.noted == [3 * megabyte..<total], "paused seek downloads its block without backfilling prefix")
        #expect(await driver.available() == 0)

        await driver.setPaused(false)
        let failure = await driver.finish()
        let complete = await driver.isComplete()
        #expect(failure == nil && complete)
    }

    @Test func coldStartPlaybackBelowThresholdHoldsAtSecondRangeLength() async throws {
        let megabyte = StreamLoader.rangeLength
        let large = Data((0..<Int(4 * megabyte)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let item = try AudioItem.fixture("song", length: large.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": large], piece: 65_536)) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        // Simulates PlaybackEngine.fill() decoding the first 3.5 s while playbackByte is still below startThreshold
        await driver.setPlaybackByte(128 << 10)
        await driver.start(source: source)
        for _ in 0..<200 where await driver.available() < StreamLoader.secondRangeLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(
            source.noted == [
                0..<StreamLoader.initialRangeLength,
                StreamLoader.initialRangeLength..<StreamLoader.secondRangeLength,
            ],
            "cold-start playback below startThreshold caps at 512 KiB instead of overshooting to 1 MiB"
        )
        #expect(await driver.available() == StreamLoader.secondRangeLength)

        // Explicit demand still overrides the cold-start cap
        await driver.demand(upTo: StreamLoader.secondRangeLength + 1)
        for _ in 0..<200 where await driver.available() < megabyte {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await driver.available() == megabyte)
        await driver.cancel()
        _ = await driver.finish()
    }

    @Test func pausedStartBelowInitialRangeHoldsAtPauseCushion() async throws {
        let megabyte = StreamLoader.rangeLength
        let large = Data((0..<Int(4 * megabyte)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let item = try AudioItem.fixture("song", length: large.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": large], piece: 65_536)) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        await driver.setPaused(true)
        // Simulates one decoded buffer while paused
        await driver.setPlaybackByte(64 << 10)
        await driver.start(source: source)
        for _ in 0..<200 where await driver.available() < StreamLoader.initialRangeLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(
            source.noted == [0..<StreamLoader.initialRangeLength],
            "paused start below initialRangeLength holds at 256 KiB instead of downloading 512 KiB"
        )
        #expect(await driver.available() == StreamLoader.initialRangeLength)

        // Explicit demand still wakes past the paused cap
        await driver.demand(upTo: StreamLoader.initialRangeLength + 1)
        for _ in 0..<200 where await driver.available() < StreamLoader.secondRangeLength {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await driver.available() == StreamLoader.secondRangeLength)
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
        for _ in 0..<200 where checks.withLock({ $0 }) < 2 {
            try await Task.sleep(for: .milliseconds(2))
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
        let parked = Task {
            await pace.wait { _ in true }
        }
        try await Task.sleep(for: .milliseconds(10))
        parked.cancel()
        await parked.value
    }

    @Test func forwardSeekIntoHeldTailAbortsPrefixDownloadOnLongFile() async throws {
        let megabyte = StreamLoader.rangeLength
        let total = 14 * megabyte
        let piece: Int64 = 65_536
        let large = Data(count: Int(total))
        let item = try AudioItem.fixture("podcast", length: Int(total))
        let source = RecordingByteSource(MemoryByteSource(files: ["podcast": large], piece: Int(piece))) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        await driver.setReadPosition(3 * megabyte)
        await driver.setPlaybackByte(total)
        await driver.start(source: source)
        for _ in 0..<400 where await driver.runEnd(from: 3 * megabyte) < total {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await driver.available() == 0)

        // Seek back into prefix, then immediately jump forward into already-held tail bytes on the first piece
        await driver.seekForwardOnFirstByte(to: 5 * megabyte)
        await driver.setReadPosition(0)
        await driver.setPlaybackByte(0)
        for _ in 0..<200 where await driver.available() == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await driver.available() == piece, "abandoned prefix range breaks after one piece when seeking into held tail")
        await driver.cancel()
        _ = await driver.finish()
    }
}

/// Runs a non-Sendable StreamLoader on one actor, matching how PlaybackEngine drives it
private actor LoaderDriver {
    private let cache: AudioCache
    private let loader: StreamLoader
    private var task: Task<AudioFailure?, Never>?
    private var jumpOnFirstByte: Int64?

    init(item: AudioItem, directory: URL, limit: Int64 = 1 << 20, paced: Bool = true) throws {
        cache = AudioCache(.init(directory: directory, limit: limit))
        loader = try StreamLoader(item: item, cache: cache, paced: paced)
    }

    func seekForwardOnFirstByte(to position: Int64) {
        jumpOnFirstByte = position
    }

    func start(
        source: any ByteSource,
        onBytes: @escaping @Sendable (Data) -> Void = { _ in }
    ) {
        task = Task {
            await loader.run(source: source) { data in
                if let target = self.jumpOnFirstByte {
                    self.jumpOnFirstByte = nil
                    self.loader.readPosition = target
                }
                onBytes(data)
            }
        }
    }

    func setPaused(_ paused: Bool) { loader.setPaused(paused) }
    func setPlaybackByte(_ byte: Int64) { loader.setPlaybackByte(byte) }
    func setUpcomingCap(_ cap: Int64?) { loader.setUpcomingCap(cap) }
    func setReadPosition(_ position: Int64) { loader.readPosition = position }
    func demand(upTo byte: Int64) { loader.demand(upTo: byte) }
    func available() -> Int64 { loader.available }
    func isComplete() -> Bool { loader.isComplete }
    func runEnd(from offset: Int64) -> Int64 { loader.runEnd(from: offset) }
    func completeFile(for key: String, length: Int64) -> URL? { cache.completeFile(for: key, length: length) }
    func cancel() { task?.cancel() }
    func finish() async -> AudioFailure? { await task?.value }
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
