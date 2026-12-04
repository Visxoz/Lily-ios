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
}
