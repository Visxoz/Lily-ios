import Foundation
import Synchronization
import Testing
@testable import YTMAudio

@Suite(.timeLimit(.minutes(1))) struct AudioTransfersTests {
    private let block = StreamLoader.rangeLength
    private let head = StreamLoader.secondRangeLength
    private let directory = TempDirectory()
    private let transfers = AudioTransfers()

    private func item(_ length: Int64) throws -> AudioItem {
        var item = try AudioItem.fixture("song", length: Int(length))
        item.transfers = transfers
        return item
    }

    private func driver(_ item: AudioItem, playing: Bool) throws -> LoaderDriver {
        try LoaderDriver(item: item, directory: directory.url.appending(path: playing ? "play" : "save"), limit: .max, paced: playing)
    }

    private var song: Data {
        var bytes = Data()
        for band in 0..<35 { bytes.append(Data(repeating: UInt8(band), count: 65_536)) }
        return bytes
    }

    @Test(arguments: [true, false])
    func playbackAndDownloadsReadEachRangeOnce(playingFirst: Bool) async throws {
        let song = song
        let total = Int64(song.count)
        let item = try item(total)
        let playback = try driver(item, playing: true)
        let download = try driver(item, playing: false)
        let source = GatedByteSource(file: song, gated: block)
        let received = Mutex(Data())
        let hear: @Sendable (Data) -> Void = { piece in received.withLock { $0.append(piece) } }
        if playingFirst {
            await playback.start(source: source, onBytes: hear)
            try await waitSettled { await playback.available() == head }
            await download.start(source: source, saving: true)
        } else {
            await download.start(source: source, saving: true)
            try await waitSettled { await download.available() == block }
            await playback.start(source: source, onBytes: hear)
        }
        try await waitSettled { await playback.available() == head }
        #expect(await playback.available() == head)
        source.open()
        #expect(await download.finish() == nil)
        let saved = try #require(await download.completeFile(for: item.cacheKey, length: total))
        #expect(try Data(contentsOf: saved) == song)
        // Removing the download mustn't leave the live player reading a different file
        try FileManager.default.removeItem(at: saved)
        await playback.setPlaybackByte(total)
        #expect(await playback.finish() == nil)
        let heard = received.withLock { $0 }
        #expect(heard == song)
        let first = playingFirst ? [0..<head, head..<block] : [0..<block]
        #expect(source.ranges == first + [block..<2 * block, 2 * block..<total])
        #expect(await playback.completeFile(for: item.cacheKey, length: total) == nil)
    }

    @Test(arguments: [true, false])
    func cancellingOneOfTwoStartsLeavesTheOtherRunning(cancelFirst: Bool) async throws {
        let song = song
        let item = try item(Int64(song.count))
        let playing = try driver(item, playing: true)
        let saving = try driver(item, playing: false)
        let source = GatedByteSource(file: song, gated: 0)
        await playing.start(source: source)
        try await waitSettled { source.ranges.count == 1 }
        await saving.start(source: source, saving: true)
        try await waitSettled { source.ranges.count == 2 }
        #expect(source.ranges == [0..<head, head..<block])
        let cancelled = cancelFirst ? playing : saving
        let survivor = cancelFirst ? saving : playing
        await cancelled.cancel()
        #expect(await cancelled.finish() == nil)
        #expect(await !cancelled.isComplete())
        source.open()
        await survivor.setPlaybackByte(Int64(song.count))
        #expect(await survivor.finish() == nil)
        #expect(await survivor.isComplete())
        let file = try #require(await survivor.completeFile(for: item.cacheKey, length: Int64(song.count)))
        #expect(try Data(contentsOf: file) == song)
        #expect(source.ranges.count { $0.lowerBound == 0 } == (cancelFirst ? 2 : 1))
    }

    @Test func aConcurrentDownloadGetsTheFirstChunkBeforeTheResponseEnds() async throws {
        let song = song
        let total = Int64(song.count)
        let item = try item(total)
        let playback = try driver(item, playing: true)
        let save = try driver(item, playing: false)
        let source = StallingByteSource(files: ["song": song], stalling: "song", after: 40_123)
        await playback.start(source: source)
        try await waitSettled { await playback.available() == 40_123 }
        await save.start(source: source, saving: true)
        try await waitSettled { await save.available() == 40_123 }
        #expect(await save.available() == 40_123)
        #expect(source.ranges == [0..<head, head..<block])
        await playback.cancel()
        #expect(await playback.finish() == nil)
        #expect(await save.finish() == nil)
        let saved = try #require(await save.completeFile(for: item.cacheKey, length: total))
        #expect(try Data(contentsOf: saved) == song)
        #expect(source.ranges.contains(40_123..<head))
        #expect(source.ranges.count { $0.lowerBound == head } == 1)
    }

    @Test func aDownloadSkipsTheQueuedTracksPrefetchUntilItsOwnDeadline() async throws {
        let song = song
        let total = Int64(song.count)
        let item = try item(total)
        let play = try driver(item, playing: true)
        let save = try driver(item, playing: false)
        let after = StreamLoader.aheadAfter
        let source = StallingByteSource(files: ["song": song], stalling: "song", after: Int(after))
        await play.setUpcomingCap(StreamLoader.upcomingLimit)
        await play.start(source: source)
        try await waitSettled(settle: .zero) { source.ranges.count >= 2 }
        #expect(source.ranges == [0..<head, head..<block])

        // Keep Play stalled so Save has to take over from the last byte on disk
        await save.start(source: source, saving: true)
        #expect(await save.finish() == nil)
        await play.cancel()
        #expect(await play.finish() == nil)
        #expect(source.ranges.count { $0.lowerBound == head } == 1)
        #expect(source.ranges.contains(after..<block))
        let saved = try #require(await save.completeFile(for: item.cacheKey, length: total))
        #expect(try Data(contentsOf: saved) == song)
    }

    @Test(arguments: [true, false])
    func aStalledSaveCannotHoldUpASeekOrPlayback(seek: Bool) async throws {
        let song = song
        let item = try item(Int64(song.count))
        let save = try driver(item, playing: false)
        let play = try driver(item, playing: true)
        let source = StallingByteSource(files: ["song": song], stalling: "song", after: 40_123)
        await save.start(source: source, saving: true)
        try await waitSettled { await save.available() == 40_123 }
        let audible = Mutex(Data())
        await play.start(source: source) { bytes in audible.withLock { $0.append(bytes) } }
        try await waitSettled(settle: .zero) { await play.available() >= 40_123 }
        if seek { await play.setReadPosition(block) }
        let start = seek ? block : 40_123
        try await waitSettled { source.ranges.contains { $0.lowerBound == start } }
        #expect(source.ranges.contains { $0.lowerBound == start })
        #expect(source.ranges.count { $0.lowerBound == 0 } == 1)
        await save.cancel()
        #expect(await save.finish() == nil)
        await play.setPlaybackByte(Int64(song.count))
        #expect(await play.finish() == nil)
        let heard = audible.withLock { $0 }
        #expect(heard == song)
    }

    @Test func warmUpReadsFromAnActiveDownloadWithoutAskingForTheStartAgain() async throws {
        let song = song
        let item = try item(Int64(song.count))
        let save = try driver(item, playing: false)
        let source = GatedByteSource(file: song, gated: block)
        await save.start(source: source, saving: true)
        try await waitSettled { await save.available() == block }
        let cache = AudioCache(.init(directory: directory.url.appending(path: "play"), limit: .max))
        let warm = try StreamLoader(item: item, cache: cache)
        await warm.warm(source: source)
        #expect(warm.available == StreamLoader.warmLength)
        #expect(StreamLoader.bytes(in: warm.reader, at: 0, count: Int(warm.available)) == song.prefix(Int(warm.available)))
        #expect(source.ranges.count { $0.lowerBound == 0 } == 1)
        source.open()
        #expect(await save.finish() == nil)
    }

    @Test func aSaveLandingDuringTheRecordCallbackWinsTheLastRename() async throws {
        let first = try item(16)
        let shared = try #require(transfers.join(first))
        defer { transfers.leave(first.cacheKey) }
        let file = directory.url.appending(path: "saved")
        try FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: true)
        try Data(count: 16).write(to: file)
        let reader = try FileHandle(forReadingFrom: file)
        var playing = AudioItem(
            id: first.id, url: first.url, headers: first.headers, contentLength: first.contentLength,
            cacheKey: first.cacheKey, loudnessDB: 0, refresh: first.refresh,
            record: {
                shared.publish(reader, through: first.contentLength, saved: true)
                return nil
            }
        )
        playing.transfers = transfers
        let play = try driver(playing, playing: true)
        await play.start(source: MemoryByteSource(files: ["song": Data(count: 16)]))
        #expect(await play.finish() == nil)
        #expect(await play.isComplete())
        #expect(await play.completeFile(for: first.cacheKey, length: first.contentLength) == nil)
    }

    @Test func joiningNeedsTheSameEncodeAndRequestContext() throws {
        let item = try item(block)
        let original = try #require(transfers.join(item))
        defer { transfers.leave(item.cacheKey) }
        func other(_ query: String, length: Int64? = nil, headers: [String: String] = [:]) throws -> AudioItem {
            let url = try #require(URL(string: "https://rr2.googlevideo.com/videoplayback?" + query))
            return AudioItem(id: "later", url: url, headers: headers, contentLength: length ?? item.contentLength,
                             cacheKey: item.cacheKey, loudnessDB: 0, refresh: item.refresh)
        }
        let verified = "itag=251&clen=\(block)&lmt=1&n=fresh"
        #expect(try original.matches(other(verified)))
        #expect(try !original.matches(other(verified, length: block - 1)))
        #expect(try !original.matches(other(verified, headers: ["User-Agent": "another client"])))
        #expect(try !original.matches(other("itag=251&clen=\(block)")))
        #expect(try !original.matches(other("itag=250&clen=\(block)&lmt=1")))
        #expect(try !original.matches(other("itag=251&clen=\(block)&lmt=2")))
    }

    @Test func cannotReportSavedAfterAFailedRename() async throws {
        let item = try item(16)
        let save = try driver(item, playing: false)
        let target = directory.url.appending(path: "save").appending(path: item.cacheKey)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        await save.start(source: MemoryByteSource(files: ["song": Data(count: 16)]), saving: true)
        #expect(await save.finish() == .storage)
        #expect(await !save.isComplete())
    }
}
