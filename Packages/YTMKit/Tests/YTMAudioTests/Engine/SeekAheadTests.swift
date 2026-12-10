import Foundation
import Testing
@testable import YTMAudio

struct SeekAheadTests {
    private let megabyte = StreamLoader.rangeLength

    /// Starting late in a file plays from its index's nearest Cluster or fragment before the bytes before it arrive,
    /// and still ends on the exact frame once they have, with the file cached whole.
    @Test(arguments: [false, true]) func playsASeekAheadBeforeTheBytesBeforeIt(mp4: Bool) async throws {
        let samples = Fixtures.signal(frames: 960_000)
        // Twenty one-second Clusters, or two fragments with an edit list to cut the end on, padded to span four blocks or more
        // Cues put each Cluster a millisecond late and the sidx the second fragment 1,600 frames early, so sound starts that far off
        let file = mp4
            ? try Fixtures.aacMP4(samples, rate: Fixtures.rate, edited: true, indexed: true, filler: 2 << 20)
            : try Fixtures.opusWebM(samples, cues: true, filler: 150_000)
        let shift: Int64 = mp4 ? 1_600 : -48
        let length = Int64(file.count)
        #expect(length > 3 * megabyte)
        // Half a second into the first Cluster or fragment of the third block, which leaves more to play than is
        // scheduled ahead, so the decoder moves to the whole file's packets part way through.
        let point = try #require(DecodableFile(file).source.seekPoints.first { $0.offset >= 2 * megabyte })
        #expect(point.offset < 3 * megabyte)
        let start = point.frame + shift + 24_000
        #expect(start < 960_000 - 240_000)
        let source = GatedByteSource(file: file, gated: megabyte)
        let playback = OfflinePlayback(source: source)
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.play(item, from: Double(start) / Fixtures.rate, paused: false, session: 1) }
        let heard = await playback.render(seconds: 0.5)
        #expect(await playback.state { !($0.heard?.loader.isComplete ?? true) }, "the second megabyte is still held back")
        source.open()
        let output = heard + (await playback.render(seconds: Double(960_000 - start) / Fixtures.rate))
        let initial = StreamLoader.initialRangeLength
        let second = StreamLoader.secondRangeLength
        let ahead = stride(from: 2 * megabyte, to: length, by: Int(megabyte)).map { $0..<min($0 + megabyte, length) }
        let rest = try #require(source.ranges.dropFirst(1 + ahead.count).first)
        #expect(source.ranges == [0..<initial] + ahead + [rest, initial..<second, second..<megabyte, megabyte..<2 * megabyte],
                "the seek's block on to the end once the header is read, then the stepped gaps")
        #expect(rest.lowerBound > 0 && rest.upperBound == initial, "the first range's rest, left for the seek")
        let decoded = try DecodableFile(file).decode(from: start + shift)
        #expect(largestError(output[480..<decoded.count], decoded[480...]) < 1e-6,
                "the item from where the seek landed, on through the switch to the whole file's packets")
        #expect(output[decoded.count...].allSatisfy { $0 == 0 }, "to its exact end")
        #expect(playback.events.last == .finished)
        let cached = await playback.state { $0.cache.completeFile(for: item.cacheKey, length: length) }
        #expect(try Data(contentsOf: try #require(cached)) == file)
    }

    /// Seeking back from a seek run to bytes held from the start plays the packets listed from there, and the
    /// download goes back to the bytes from the start.
    @Test func seeksBackOutOfASeekRun() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 960_000), cues: true, filler: 150_000)
        let point = try #require(DecodableFile(file).source.seekPoints.first { $0.offset >= 2 * megabyte })
        let playback = OfflinePlayback(source: GatedByteSource(file: file, gated: megabyte))
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.play(item, from: Double(point.frame + 24_000) / Fixtures.rate, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.5)
        #expect(await playback.state { $0.heard?.loader.readPosition } == point.offset, "the download follows the run")
        playback.engine.send { $0.seek(to: 0.5, session: 1) }
        let output = await playback.render(seconds: 0.5)
        #expect(await playback.state { $0.heard?.loader.readPosition } == 0)
        let decoded = try DecodableFile(file).decode(from: 24_000, limit: 24_000)
        #expect(largestError(output[480..<24_000], decoded[480...]) < 1e-6, "the item from 0.5 s, on the packets listed from the start")
    }

    /// A file past `skipPrefixOver` sought past `skipPrefixAfter` skips the prefix and still plays through to its end
    @Test(arguments: [false, true]) func playsLongFileSoughtPastSkipPrefixThresholdToTheEnd(mp4: Bool) async throws {
        let samples = Fixtures.signal(frames: 192_000)
        // Padded past 12 MiB so `skipsPrefix` holds on a seek past 2 MiB
        let file = mp4
            ? try Fixtures.aacMP4(samples, rate: Fixtures.rate, edited: true, indexed: true, filler: 7 << 20)
            : try Fixtures.opusWebM(samples, cues: true, filler: 3_500_000)
        let length = Int64(file.count)
        #expect(length > HeldBlocks.skipPrefixOver)
        let parsed = try DecodableFile(file).source
        // Past halfway and past `skipPrefixAfter` so a missing `firstFrame` would truncate playback immediately
        let point = try #require(
            parsed.seekPoints.last { $0.offset > HeldBlocks.skipPrefixAfter && $0.frame < 160_000 }
        )
        let start = point.frame + 12_000
        let source = RecordingByteSource(MemoryByteSource(files: ["long": file], piece: 65_536)) { $2 }
        let playback = OfflinePlayback(source: source)
        let item = try AudioItem.fixture("long", length: file.count)
        playback.engine.send { $0.play(item, from: Double(start) / Fixtures.rate, paused: false, session: 1) }
        var output: [Float] = []
        for _ in 0..<200 where !playback.events.contains(.finished) {
            output += await playback.render(seconds: 0.1)
        }
        #expect(playback.events.last == .finished)
        let expectedFrames = Int(192_000 - start)
        // Plays through to the real end rather than truncating at EOF of the seek run
        #expect(output.count >= expectedFrames - 4_096 && peak(output.prefix(expectedFrames - 4_096).suffix(4_800)) > 0.05)
        let cached = await playback.state { $0.cache.completeFile(for: item.cacheKey, length: length) }
        #expect(cached == nil, "partial long file is never committed to cache")
        #expect(!source.noted.contains(megabyte..<2 * megabyte), "prefix blocks past the header are not backfilled")
    }

    /// Finishing a long sought track whose loader parked in `pace.wait` cancels the task and discards its `.part` file
    @Test func longSoughtTrackCancelsParkedLoaderAndRemovesPartOnCompletion() async throws {
        let samples = Fixtures.signal(frames: 192_000)
        let file = try Fixtures.opusWebM(samples, cues: true, filler: 3_500_000)
        let length = Int64(file.count)
        #expect(length > HeldBlocks.skipPrefixOver)
        let parsed = try DecodableFile(file).source
        let point = try #require(
            parsed.seekPoints.last { $0.offset > HeldBlocks.skipPrefixAfter && $0.frame < 160_000 }
        )
        let start = point.frame + 12_000
        let source = MemoryByteSource(files: ["long": file], piece: 65_536)
        let playback = OfflinePlayback(source: source)
        let item = try AudioItem.fixture("long", length: file.count)
        playback.engine.send { $0.play(item, from: Double(start) / Fixtures.rate, paused: false, session: 1) }

        for _ in 0..<400 {
            let parked = await playback.state { engine -> Bool in
                guard let loader = engine.heard?.loader else { return false }
                return loader.skipsPrefix && loader.runEnd(from: loader.readPosition) >= length
            }
            if parked { break }
            _ = await playback.render(seconds: 0.05)
        }
        let (download, directory) = await playback.state { ($0.heard?.download, $0.cache.directory) }
        let initial = try #require(download)
        var task: Task<Void, Never>? = initial
        #expect(task?.isCancelled == false, "loader task is still parked before the track ends")

        for _ in 0..<200 where !playback.events.contains(.finished) {
            _ = await playback.render(seconds: 0.1)
        }
        #expect(playback.events.last == .finished)
        #expect(task?.isCancelled == true, "retire cancels the parked loader task when the track finishes")

        let exited = await waitForExit(try #require(task))
        task = nil
        #expect(exited, "parked loader task exited promptly after retirement")

        var parts: [String] = []
        for _ in 0..<100 {
            parts = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasSuffix(".part") }
            if parts.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(parts.isEmpty, "no .part files leaked after retiring the long sought track")
    }

    private func waitForExit(_ task: Task<Void, Never>) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await task.value
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Seeking inside an active seek run keeps `playbackByte` aligned to the run's packets rather than resetting to 0
    @Test func seekWithinActiveSeekRunPreservesPlaybackByte() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 960_000), cues: true, filler: 150_000)
        let points = try DecodableFile(file).source.seekPoints
        let point = try #require(points.first { $0.offset >= 2 * megabyte })
        let later = try #require(points.first { $0.offset > point.offset + 256_000 })
        let playback = OfflinePlayback(source: GatedByteSource(file: file, gated: megabyte))
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.play(item, from: Double(point.frame + 24_000) / Fixtures.rate, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.5)
        for _ in 0..<200 where await playback.state({ $0.heard?.loader.runEnd(from: point.offset) ?? 0 }) <= later.offset + 50_000 {
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = await playback.render(seconds: 0.1)
        let allowedAfterSeek = await playback.state { engine -> Int64 in
            engine.heard?.seek(to: Double(later.frame + 12_000) / Fixtures.rate)
            return engine.heard?.loader.pace.allowedEnd() ?? 0
        }
        #expect(allowedAfterSeek > later.offset + StreamLoader.playCushion, "seek inside active run updates playbackByte from run packets")
    }
}
