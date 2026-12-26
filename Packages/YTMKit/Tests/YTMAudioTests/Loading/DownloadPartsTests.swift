import Foundation
import Synchronization
import Testing
@testable import YTMAudio

/// Goes quiet at byte `cut` of any file, until `open`
private final class CutLink: PlainByteSource {
    static let cut = 3 * StreamLoader.rangeLength / 2
    private let files: [String: Data]
    private let state = Mutex<(ranges: [Range<Int64>], isOpen: Bool, held: [AsyncThrowingStream<Data, any Error>.Continuation])>(([], false, []))

    init(_ files: [String: Data]) { self.files = files }

    func open() { state.withLock { $0.isOpen = true; $0.ranges = [] } }
    func close() { state.withLock { $0.isOpen = false } }
    /// Since it opened, if it has
    var ranges: [Range<Int64>] { state.withLock(\.ranges) }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let file = files.first { url.absoluteString.contains($0.key) }?.value ?? Data()
        let end = min(range.upperBound, Int64(file.count))
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        state.withLock { state in
            state.ranges.append(range)
            let stop = state.isOpen ? end : min(end, Self.cut)
            if stop > range.lowerBound { continuation.yield(file.subdata(in: Int(range.lowerBound)..<Int(stop))) }
            if stop == end { continuation.finish() } else { state.held.append(continuation) }
        }
        return stream
    }
}

@Suite(.timeLimit(.minutes(1))) struct DownloadPartsTests {
    private let directory = TempDirectory()
    private let song = StreamLoaderTests.patternData(count: Int(3 * StreamLoader.rangeLength + 100))
    private let other = Data(repeating: 7, count: Int(3 * StreamLoader.rangeLength + 100))

    private func downloader(_ source: any ByteSource) -> AudioDownloader {
        AudioDownloader(directory: directory.url.appending(path: "kept"), playCache: directory.url.appending(path: "play"), source: source)
    }

    private func item(
        _ query: String, id: String = "song", fetch: AudioItem.Fetch? = nil, lastModified: UInt64? = nil, pinned: AudioItem.Pinned? = nil
    ) throws -> AudioItem {
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?\(query)"))
        var item = AudioItem(
            id: id, url: url, headers: [:], contentLength: Int64(song.count), cacheKey: "\(id)-251", loudnessDB: 0,
            refresh: { _ in (url: url, headers: [:], fetch: nil) }, fetch: fetch, pinned: pinned
        )
        item.lastModified = lastModified
        return item
    }

    private func address(_ encode: String) -> String { "itag=251&clen=\(song.count)&\(encode)" }

    /// Downloads up to the cut, then is cancelled as going offline does
    private func cutShort(_ item: AudioItem, in downloader: AudioDownloader) async {
        let (steps, sink) = AsyncStream.makeStream(of: Double.self)
        let task = Task { try await downloader.download(item) { sink.yield($0) } }
        for await step in steps where step > 0.45 { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    private var partFiles: Int {
        directory.url.appending(path: "kept").fileNames().count { $0.hasSuffix(".part") }
    }

    @Test func carriesOnAtAFreshAddressOfTheSameFile() async throws {
        let link = CutLink(["lmt=1": song])
        let downloader = downloader(link)
        await cutShort(try item(address("lmt=1&n=a")), in: downloader)
        #expect(await downloader.partIDs == ["song"])
        link.open()
        let first = Mutex<Double?>(nil)
        try await downloader.download(item(address("lmt=1&n=b"))) { step in first.withLock { $0 = $0 ?? step } }
        #expect(link.ranges.first?.lowerBound == CutLink.cut && link.ranges.allSatisfy { $0.lowerBound >= CutLink.cut })
        // The bytes held come to just under half, and the first new ones pass it
        #expect((0.45..<0.5).contains(first.withLock { $0 ?? 0 }), "progress carries on")
        #expect(try Data(contentsOf: downloader.file(for: "song-251")) == song)
        #expect(await downloader.partIDs.isEmpty && partFiles == 0)
    }

    @Test(arguments: [("lmt=1", "lmt=2"), ("enc=1", "enc=2")])
    func bytesOfTwoEncodesAreNeverJoined(before: String, after: String) async throws {
        let link = CutLink([before: song, after: other])
        let downloader = downloader(link)
        await cutShort(try item(address(before)), in: downloader)
        link.open()
        try await downloader.download(item(address(after))) { _ in }
        #expect(link.ranges.first?.lowerBound == 0)
        #expect(try Data(contentsOf: downloader.file(for: "song-251")) == other)
        #expect(await downloader.partIDs.isEmpty && partFiles == 0)
    }

    /// SABR's address names no encode, so its stamp decides, and the fresh session is the one asked
    @Test(arguments: [1, 2, nil] as [UInt64?])
    func aSABRDownloadCarriesOnOnlyWithItsOwnEncode(stamp: UInt64?) async throws {
        let (old, fresh) = (CutLink(["sabr": song]), CutLink(["sabr": stamp == 1 ? song : other]))
        fresh.open()
        func sabr(_ link: CutLink, _ stamp: UInt64?) throws -> AudioItem {
            let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?sabr=1"))
            return try item("sabr=1", fetch: { link.bytes(of: url, headers: [:], range: $0) }, lastModified: stamp)
        }
        let downloader = downloader(CutLink([:]))
        await cutShort(try sabr(old, 1), in: downloader)
        // Would answer if asked again, so a resume with the old session fails here rather than hangs
        old.open()
        try await downloader.download(sabr(fresh, stamp)) { _ in }
        #expect(old.ranges.isEmpty)
        #expect(fresh.ranges.map(\.lowerBound) == [stamp == 1 ? CutLink.cut : 0])
        #expect(try Data(contentsOf: downloader.file(for: "song-251")) == (stamp == 1 ? song : other))
    }

    @Test func holdsTwoPartsAtMostAndDropsThemWithTheirFiles() async throws {
        let downloader = downloader(CutLink(["lmt=1": song]))
        for id in ["a", "b", "c"] { await cutShort(try item(address("lmt=1"), id: id), in: downloader) }
        #expect(await downloader.partIDs == ["b", "c"])
        #expect(partFiles == 2)
        await downloader.dropParts(of: ["b"])
        #expect(await downloader.partIDs == ["c"])
        #expect(partFiles == 1)
    }

    /// As the loader ends once a connection has been silent for a minute
    @Test func aDownloadThatLostItsConnectionForGoodCarriesOn() async throws {
        let (song, cut) = (song, CutLink.cut)
        let downloader = downloader(CutLink([:]))
        let lost = try item("sabr=1", fetch: { range in
            AsyncThrowingStream {
                $0.yield(song.subdata(in: Int(range.lowerBound)..<Int(cut)))
                $0.finish(throwing: AudioFailure.dropped)
            }
        }, lastModified: 1)
        await #expect(throws: AudioFailure.dropped) { try await downloader.download(lost) { _ in } }
        #expect(await downloader.partIDs == ["song"])
        let fresh = CutLink(["sabr": song])
        fresh.open()
        let url = lost.url
        try await downloader.download(item("sabr=1", fetch: { fresh.bytes(of: url, headers: [:], range: $0) }, lastModified: 1)) { _ in }
        #expect(fresh.ranges.map(\.lowerBound) == [cut])
        #expect(try Data(contentsOf: downloader.file(for: "song-251")) == song)
    }

    /// Only the bytes missing need room, and other songs' parts go before a download is refused
    @Test func heldPartsNeverStandInADownloadsWay() async throws {
        let link = CutLink(["lmt=1": song])
        let (kept, length) = (directory.url.appending(path: "kept"), Int64(song.count))
        let free = Mutex<Int64>(length)
        let downloader = AudioDownloader(directory: kept, playCache: directory.url.appending(path: "play"), source: link) { _ in
            let held = Int64(kept.fileNames().count { $0.hasSuffix(".part") }) * CutLink.cut
            return AudioDownloader.reserveBytes + free.withLock { $0 } - held
        }
        await cutShort(try item(address("lmt=1"), id: "a"), in: downloader)
        link.open()
        try await downloader.download(item(address("lmt=1"), id: "a")) { _ in }
        #expect(link.ranges.first?.lowerBound == CutLink.cut, "resumed in the room left")

        link.close()
        await cutShort(try item(address("lmt=1"), id: "b"), in: downloader)
        link.open()
        try await downloader.download(item(address("lmt=1"), id: "c")) { _ in }
        #expect(try Data(contentsOf: downloader.file(for: "c-251")) == song)
        #expect(await downloader.partIDs.isEmpty)

        free.withLock { $0 = length - 1 }
        await #expect(throws: AudioFailure.storage) { try await downloader.download(item(address("lmt=1"), id: "d")) { _ in } }
    }

    /// Whether its own file can't be made, here for too long a name, or can't be written
    @Test(arguments: [String(repeating: "x", count: 300), "song"]) func aDownloadWithNoRoomFreesTheOtherPart(id: String) async throws {
        let downloader = downloader(CutLink(["lmt=1": song]))
        await cutShort(try item(address("lmt=1"), id: "a"), in: downloader)
        let full = try item("sabr=1", id: id, fetch: { _ in AsyncThrowingStream { $0.finish(throwing: AudioFailure.storage) } }, lastModified: 1)
        await #expect(throws: AudioFailure.storage) { try await downloader.download(full) { _ in } }
        #expect(await downloader.partIDs.isEmpty && partFiles == 0)
    }

    @Test func aCancelledPinnedDownloadLeavesNoPart() async throws {
        let pinned = AudioItem.Pinned(
            admits: { _ in true }, head: Data("fLaC".utf8), total: Int64(song.count), reachable: { true }, admitsAddress: { _ in true }
        )
        let downloader = downloader(CutLink(["lmt=1": song]))
        await cutShort(try item(address("lmt=1"), pinned: pinned), in: downloader)
        #expect(await downloader.partIDs.isEmpty)
    }

    @Test func aRefusedDownloadLeavesNoPart() async throws {
        let downloader = downloader(MemoryByteSource(files: ["lmt=1": song], refuseFrom: StreamLoader.rangeLength))
        await #expect(throws: AudioFailure.refused) { try await downloader.download(item(address("lmt=1"))) { _ in } }
        #expect(await downloader.partIDs.isEmpty && partFiles == 0)
    }
}
