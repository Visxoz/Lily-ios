import Foundation
import Testing
@testable import YTMAudio

struct LocalReplayTests {
    private let folder = TempDirectory()

    private func cached(_ file: Data) async throws -> (AudioItem, StreamLoader, URL) {
        let cache = AudioCache(.init(directory: folder.url, limit: .max))
        let item = try AudioItem.fixture("local", length: file.count)
        let first = try StreamLoader(item: item, cache: cache)
        let fetched = await first.run(source: MemoryByteSource(files: ["local": file]))
        try #require(fetched == nil)
        let reader = try StreamLoader(item: item, cache: cache, paced: true)
        try #require(reader.playsCopy)
        let url = try #require(cache.completeFile(for: item.cacheKey, length: item.contentLength))
        return (item, reader, url)
    }

    @Test func keepingAChunkDoesNotLetALaterReadChangeIt() async throws {
        var file = Data()
        for n in 0..<67 { file.append(Data(repeating: UInt8(n), count: 16_393)) }
        let (_, reader, _) = try await cached(file)
        let unused = RecordingByteSource(MemoryByteSource(files: [:])) { $2 }
        var chunks: [Data] = []
        let failure = await reader.run(source: unused) { chunks.append($0) }
        #expect(failure == nil && chunks.count > 2)
        #expect(chunks.reduce(into: Data()) { $0.append($1) } == file)
        #expect(unused.noted.isEmpty)
    }

    @Test func missingBytesAreReportedInsteadOfPlayingThePreviousChunkAgain() async throws {
        let file = StreamLoaderTests.patternData(count: 1 << 20)
        let (_, reader, url) = try await cached(file)
        let writer = try FileHandle(forWritingTo: url)
        defer { try? writer.close() }
        try writer.truncate(atOffset: 300_000)
        var bytes = 0
        let failure = await reader.run(source: MemoryByteSource(files: [:])) { bytes += $0.count }
        #expect(failure == .damaged && bytes <= 300_000)
        let skipped = await reader.run(source: MemoryByteSource(files: [:]), skipPayload: { $0 })
        #expect(skipped == .damaged, "the last byte of a skipped box still needs to exist")
    }

    @Test(arguments: [false, true])
    func theSampleTableAloneFindsEveryPacket(moovLast: Bool) async throws {
        let signal = Fixtures.signal(frames: 100_000)
        let file = try Fixtures.plainAAC(signal, layout: .init(gap: 32_000, wide: true, moovLast: moovLast)).file
        try await checkLocalMovie(file)
    }

    @Test func skippingTheSpaceBetweenFragmentsKeepsTheirOffsets() async throws {
        let file = try Fixtures.aacMP4(Fixtures.signal(frames: 90_000), edited: true, indexed: true, filler: 650_000)
        try await checkLocalMovie(file)
    }

    private func checkLocalMovie(_ file: Data) async throws {
        let reference = try DecodableFile(file)
        let (item, reader, _) = try await cached(file)
        let track = Track(item: item, loader: reader, startAt: 0, announcesStart: true)
        var bytes = 0
        let failure = await reader.run(source: MemoryByteSource(files: [:]), onBytes: { data in
            bytes += data.count
            track.receive(data)
        }, skipPayload: track.skipPayload)
        try #require(failure == nil && track.failure == nil)
        #expect(bytes < file.count / 2)
        let source = try #require(track.source)
        #expect(Fixtures.entries(source) == Fixtures.entries(reference.source))
        #expect(source.seekPoints.map(\.offset) == reference.source.seekPoints.map(\.offset))
        let frames = try reference.decode().count
        #expect(track.length == Int64(frames))
        for frame in [0, 17_987, 78_301] {
            track.seek(to: Double(frame) / 44_100)
            guard case .frames(let count) = track.supply(), let channels = track.channels else {
                Issue.record("no sound after the seek")
                return
            }
            let actual = Array(UnsafeBufferPointer(start: channels.left, count: count))
            let expected = try reference.decode(from: Int64(frame), limit: count)
            #expect(actual == expected)
        }
    }
}
