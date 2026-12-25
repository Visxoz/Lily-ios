import Foundation
import Synchronization
import Testing
@testable import YTMAudio

/// Where a seek's requests start and end, and that whatever the order every byte is written once, in its place
@Suite(.timeLimit(.minutes(1))) struct SeekRangeTests {
    private let megabyte = StreamLoader.rangeLength
    private let directory = TempDirectory()

    private func loader(_ item: AudioItem, paced: Bool = false) throws -> StreamLoader {
        let loader = try StreamLoader(
            item: item, cache: AudioCache(.init(directory: directory.url, limit: 16 << 20)), baseRetryDelay: .zero
        )
        loader.pace.setPaced(paced)
        return loader
    }

    @Test func aSeekStartsAtItsByteAloneAndOneBackFillsOnlyWhatItSkipped() async throws {
        let file = StreamLoaderTests.patternData(count: Int(3 * megabyte + 100))
        let total = Int64(file.count)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file], piece: 16_384)) { $2 }
        let loader = try loader(.fixture("song", length: file.count))
        let (seek, back) = (megabyte + 300_000, megabyte + 100_000)
        var received = Data()
        var asked: [Int] = []
        let failure = await loader.run(source: source, onBytes: { piece in
            if received.isEmpty { loader.readPosition = seek }
            received.append(piece)
        }, onElsewhere: {
            asked.append(source.noted.count)
            if loader.runEnd(from: seek) >= 2 * megabyte { loader.readPosition = back }
        })
        #expect(failure == nil && received == file && loader.isComplete)
        #expect(asked.first == 2, "nothing shares the connection with the seek's first bytes")
        #expect(source.noted == [
            0..<megabyte, seek..<2 * megabyte, 2 * megabyte..<3 * megabyte, back..<seek,
            3 * megabyte..<total, 16_384..<megabyte, megabyte..<back,
        ], "then every range on to a megabyte boundary or the bytes held")
    }

    /// Seeks to `target` with half of the first megabyte in and the second on its way, which is never asked for twice
    @Test(arguments: [800_000, 1_048_576 + 10, 1_048_576 + 900_000] as [Int64])
    func aSeekWithinWhatIsOnItsWayKeepsIt(target: Int64) async throws {
        let file = StreamLoaderTests.patternData(count: Int(3 * megabyte + 100))
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file], piece: 16_384)) { $2 }
        let loader = try loader(.fixture("song", length: file.count))
        var received = Data()
        let failure = await loader.run(source: source) { piece in
            received.append(piece)
            if Int64(received.count) == megabyte / 2 { loader.readPosition = target }
        }
        #expect(failure == nil && received == file)
        let left = target < megabyte ? [] : [megabyte / 2..<megabyte]
        #expect(source.noted == [
            0..<megabyte, megabyte..<2 * megabyte, 2 * megabyte..<3 * megabyte, 3 * megabyte..<3 * megabyte + 100,
        ] + left)
    }

    /// A seek back to a gap that runs up to the range on its way leaves that range to follow it
    @Test func aSeekJustShortOfTheRangeAheadKeepsIt() async throws {
        let file = StreamLoaderTests.patternData(count: Int(4 * megabyte))
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file], piece: 16_384)) { $2 }
        let loader = try loader(.fixture("song", length: file.count))
        let back = megabyte + 300_000
        var received = Data()
        let failure = await loader.run(source: source, onBytes: { piece in
            if received.isEmpty { loader.readPosition = 2 * megabyte }
            received.append(piece)
        }, onElsewhere: {
            if loader.runEnd(from: 2 * megabyte) == 3 * megabyte { loader.readPosition = back }
        })
        #expect(failure == nil && received == file)
        #expect(source.noted == [
            0..<megabyte, 2 * megabyte..<3 * megabyte, 3 * megabyte..<4 * megabyte, back..<2 * megabyte,
            16_384..<megabyte, megabyte..<back,
        ])
    }

    /// Even as a connection starts over, since too little is left of the megabyte to hold the next back for
    @Test func aSeekToTheEndOfAMegabyteAsksAheadAtOnce() async throws {
        let file = StreamLoaderTests.patternData(count: Int(3 * megabyte))
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file])) { $2 }
        let loader = try loader(.fixture("song", length: file.count))
        let seek = 2 * megabyte - 20_000
        loader.readPosition = seek
        var received = Data()
        var asked: [Range<Int64>] = []
        let failure = await loader.run(source: source, onBytes: { received.append($0) }, onElsewhere: {
            if asked.isEmpty { asked = source.noted }
        })
        #expect(failure == nil && received == file)
        #expect(asked == [seek..<2 * megabyte, 2 * megabyte..<3 * megabyte])
    }

    @Test func aPausedSeekIntoTheRangeAheadStillFetchesIt() async throws {
        let file = StreamLoaderTests.patternData(count: Int(4 * megabyte))
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file], piece: 16_384)) { $2 }
        let loader = try loader(.fixture("song", length: file.count), paced: true)
        loader.pace.setPlaybackByte(megabyte)
        let target = 2 * megabyte + 10
        var received = Data()
        let failure = await loader.run(source: source, onBytes: { piece in
            received.append(piece)
            guard Int64(received.count) == megabyte + megabyte / 2 else { return }
            loader.pace.setPaused(true)
            loader.readPosition = target
        }, onElsewhere: {
            if loader.runEnd(from: target) >= 3 * megabyte { loader.pace.setPaused(false) }
        })
        #expect(failure == nil && received == file)
        #expect(source.noted.count { $0.contains(target) } == 1)
    }

    /// The gap is asked for while the seek's range, in the same megabyte, is still on its way
    @Test func theGapBeforeASeekStopsShortOfIt() async throws {
        let file = StreamLoaderTests.patternData(count: 1_500_000)
        let source = RecordingByteSource(MemoryByteSource(files: ["song": file])) { $2 }
        let loader = try loader(.fixture("song", length: file.count))
        var received = Data()
        let failure = await loader.run(source: source, onBytes: { piece in
            if received.isEmpty { loader.readPosition = megabyte }
            received.append(piece)
        }, onElsewhere: {
            if loader.runEnd(from: megabyte) == 1_500_000 { loader.readPosition = 900_000 }
        })
        #expect(failure == nil && received == file)
        #expect(source.noted == [0..<megabyte, megabyte..<1_500_000, 900_000..<megabyte, 4_096..<900_000])
    }

    /// `HeldBlocks.put` asserts no write overlaps, so this holds only if none does
    @Test(arguments: [false, true], [false, true])
    func randomSeeksCutsAndDropsLeaveTheWholeFile(fetched: Bool, paced: Bool) async throws {
        for seed in 1...12 as ClosedRange<UInt64> {
            var random = Seeded(state: seed)
            let file = StreamLoaderTests.patternData(count: Int.random(in: 300_000...2_600_000, using: &random))
            let total = Int64(file.count)
            let source = CuttingByteSource(file: file, seed: seed)
            let plain = try AudioItem.fixture("song", length: file.count)
            let item = fetched ? AudioItem(
                id: plain.id, url: plain.url, headers: [:], contentLength: total, cacheKey: plain.cacheKey, loudnessDB: 0,
                refresh: plain.refresh, fetch: { source.bytes(of: plain.url, headers: [:], range: $0) }
            ) : plain
            let loader = try loader(item, paced: paced)
            loader.pace.setPlaybackByte(total)
            var received = Data()
            func seek() {
                guard Int.random(in: 0..<4, using: &random) == 0 else { return }
                loader.readPosition = Bool.random(using: &random) ? Int64.random(in: 0..<total, using: &random) : 0
            }
            let failure = await loader.run(source: source, onBytes: { piece in
                received.append(piece)
                seek()
            }, onElsewhere: seek)
            #expect(failure == nil && received == file && loader.isComplete, "seed \(seed)")
            #expect(FileManager.default.contents(atPath: directory.url.appending(path: AudioCache.safeName(item.cacheKey)).path) == file, "seed \(seed)")
        }
    }

    /// Seeds the seeks and each side's cuts, though how the two tasks interleave varies run to run
    @Test func randomSeeksWhileADownloadSharesTheFileLeaveBothWhole() async throws {
        for seed in 1...8 as ClosedRange<UInt64> {
            var random = Seeded(state: seed)
            let file = StreamLoaderTests.patternData(count: 2_300_000)
            var item = try AudioItem.fixture("song", length: file.count)
            item.transfers = AudioTransfers()
            let folder = directory.url.appending(path: "\(seed)")
            let play = try LoaderDriver(item: item, directory: folder.appending(path: "play"), limit: .max, baseRetryDelay: .zero)
            let save = try LoaderDriver(item: item, directory: folder.appending(path: "save"), limit: .max, paced: false, baseRetryDelay: .zero)
            await play.setPlaybackByte(Int64(file.count))
            let heard = Mutex(Data())
            await play.start(source: CuttingByteSource(file: file, seed: seed)) { piece in heard.withLock { $0.append(piece) } }
            await save.start(source: CuttingByteSource(file: file, seed: seed + 100), saving: true)
            for _ in 0..<40 {
                await play.setReadPosition(Int64.random(in: 0..<Int64(file.count), using: &random))
                await Task.yield()
            }
            #expect(await play.finish() == nil)
            #expect(await save.finish() == nil)
            #expect(heard.withLock { $0 } == file, "seed \(seed)")
            let saved = try #require(await save.completeFile(for: item.cacheKey, length: Int64(file.count)))
            #expect(try Data(contentsOf: saved) == file, "seed \(seed)")
        }
    }
}

/// Answers in pieces of any size, most ranges ending early or losing the connection at a random byte
private final class CuttingByteSource: PlainByteSource {
    private let file: Data
    private let random: Mutex<Seeded>

    init(file: Data, seed: UInt64) {
        self.file = file
        random = Mutex(Seeded(state: ~seed))
    }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        random.withLock { random in
            let whole = Int(range.lowerBound)..<Int(min(range.upperBound, Int64(file.count)))
            let cut = Int.random(in: 0..<3, using: &random)
            let end = cut == 0 ? whole.upperBound : Int.random(in: (whole.lowerBound + 1)...whole.upperBound, using: &random)
            var at = whole.lowerBound
            while at < end {
                let next = min(end, at + Int.random(in: 1...60_000, using: &random))
                continuation.yield(file.subdata(in: at..<next))
                at = next
            }
            continuation.finish(throwing: cut == 1 ? URLError(.networkConnectionLost) : nil)
        }
        return stream
    }
}
