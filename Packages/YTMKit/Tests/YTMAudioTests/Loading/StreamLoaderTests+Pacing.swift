import Foundation
import Synchronization
import Testing
@testable import YTMAudio

extension StreamLoaderTests {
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
        let (source, driver) = try pacedFixture(megabytes: 4)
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
        #expect(failure == nil && complete && arrived.withLock { $0 } == 4 * megabyte)
    }

    @Test func pacedLoaderRespectsUpcomingCapUntilPromotedAndRespondsToDemand() async throws {
        let megabyte = StreamLoader.rangeLength
        let (source, driver) = try pacedFixture(megabytes: 3)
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
        try await waitSettled(settle: .zero) { await driver.runEnd(from: 3 * megabyte) >= 8 * megabyte }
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
        // Past startThreshold, burst pacing kicks in straight away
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
        #expect(pace.allowedEnd() == megabyte + StreamLoader.pauseCushion, "paused holds a small cushion")
        pace.setPaused(false)
        pace.setUpcomingCap(StreamLoader.upcomingLimit)
        #expect(pace.allowedEnd() == StreamLoader.upcomingLimit, "a queued next track holds its first megabyte")
    }

    @Test func aSettledSongWakesTheRadioOnceOrTwice() {
        // Four minutes at 128 and 256 kbps finish in two wakes, ten minutes at 256 takes five
        let low = wakes(total: 3_840_000)
        #expect(low.all == 2 && low.bursts == 1, "start cushion plus one burst takes the whole song")
        let high = wakes(total: 7_680_000)
        #expect(high.all == 2 && high.bursts == 1, "songs up to 8 MiB take the start cushion and one burst")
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

    private func pacedFixture(megabytes: Int64) throws -> (source: RecordingByteSource<Range<Int64>>, driver: LoaderDriver) {
        let large = Self.patternData(count: Int(megabytes * StreamLoader.rangeLength))
        let item = try AudioItem.fixture("song", length: large.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": large], piece: 65_536)) { $2 }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let driver = try LoaderDriver(item: item, directory: directory, paced: true)
        return (source, driver)
    }

    @Test func pausedShortFileSeekNearEndDoesNotBackfillPrefix() async throws {
        let megabyte = StreamLoader.rangeLength
        let total = 4 * megabyte
        let (source, driver) = try pacedFixture(megabytes: 4)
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
        let (source, driver) = try pacedFixture(megabytes: 4)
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
        let (source, driver) = try pacedFixture(megabytes: 4)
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
        try await waitSettled(settle: .zero) { checks.withLock { $0 } >= 2 }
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
        try await waitSettled(settle: .zero) { parkedChecks.withLock { $0 } >= 2 }
        parked.cancel()
        await parked.value
    }
}
