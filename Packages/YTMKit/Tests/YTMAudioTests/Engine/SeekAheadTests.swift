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
        let heard = await playback.heard(seconds: 0.5)
        #expect(await playback.state { !($0.heard?.loader.isComplete ?? true) }, "the second megabyte is still held back")
        source.open()
        let output = heard + (await playback.render(seconds: Double(960_000 - start) / Fixtures.rate))
        let second = StreamLoader.secondRangeLength
        let ahead = [point.offset..<3 * megabyte] + stride(from: 3 * megabyte, to: length, by: Int(megabyte)).map { $0..<min($0 + megabyte, length) }
        let rest = try #require(source.ranges.dropFirst(1 + ahead.count).first)
        #expect(source.ranges == [0..<second] + ahead + [rest, second..<megabyte, megabyte..<2 * megabyte, 2 * megabyte..<point.offset],
                "the seek's own byte on to the end once the header is read, then the stepped gaps")
        #expect(rest.lowerBound > 0 && rest.upperBound == second, "the first range's rest, left for the seek")
        let decoded = try DecodableFile(file).decode(from: start + shift)
        expectClose(
            output[480..<decoded.count], decoded[480...],
            "the item from where the seek landed, on through the switch to the whole file's packets"
        )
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
        let output = await playback.heard(seconds: 0.5)
        #expect(await playback.state { $0.heard?.loader.readPosition } == 0)
        let decoded = try DecodableFile(file).decode(from: 24_000, limit: 24_000)
        expectClose(output[480..<24_000], decoded[480...], "the item from 0.5 s, on the packets listed from the start")
    }

    /// A plain seek mid-wave eases what was playing out over the limiter's delay rather than cutting it
    @Test func aSeekFadesTheOldSoundOutRatherThanClicking() async throws {
        let tone = Fixtures.wave(192_000) { Float(0.5 * sin(Double($0) * 2 * .pi * 110 / Fixtures.rate)) }
        let (playback, _, item) = try OfflinePlayback.single(tone)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let before = await playback.render(seconds: 0.3)
        playback.engine.send { $0.seek(to: 2.0125, session: 1) }
        let output = before + (await playback.render(seconds: 0.3))
        // A cut there would step by about 0.4
        let worst = maxStep(output)
        #expect(worst < 0.1, "stepped by \(worst)")
    }

    /// A file past `skipPrefixOver` sought past `skipPrefixAfter` fetches the prefix last and plays through to its end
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
        let playback = OfflinePlayback(source: MemoryByteSource(files: ["long": file], piece: 65_536))
        let item = try AudioItem.fixture("long", length: file.count)
        playback.engine.send { $0.play(item, from: Double(start) / Fixtures.rate, paused: false, session: 1) }
        var output: [Float] = []
        for _ in 0..<200 {
            guard !playback.events.contains(.finished) else { break }
            output += await playback.render(seconds: 0.1)
        }
        #expect(playback.events.last == .finished)
        let expectedFrames = Int(192_000 - start)
        // Plays through to the real end rather than truncating at EOF of the seek run
        #expect(output.count >= expectedFrames - 4_096 && peak(output.prefix(expectedFrames - 4_096).suffix(4_800)) > 0.05)
    }

    private func seekRun() throws -> (Data, SeekPoint, SeekPoint, Int64) {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 960_000), cues: true, filler: 150_000)
        let points = try DecodableFile(file).source.seekPoints
        let point = try #require(points.first { $0.offset >= 2 * megabyte })
        let later = try #require(points.first { $0.offset > point.offset + 256_000 })
        // The first 150 KB of each cluster is padding. Wait for the whole target cluster.
        let next = try #require(points.first { $0.offset > later.offset })
        return (file, point, later, next.offset)
    }

    /// Seeking inside an active seek run keeps `playbackByte` aligned to the run's packets rather than resetting to 0
    @Test func seekWithinActiveSeekRunPreservesPlaybackByte() async throws {
        let (file, point, later, end) = try seekRun()
        let playback = OfflinePlayback(source: GatedByteSource(file: file, gated: megabyte))
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.play(item, from: Double(point.frame + 24_000) / Fixtures.rate, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.5)
        for _ in 0..<1_000 {
            guard await playback.state({ $0.heard?.loader.runEnd(from: point.offset) ?? 0 }) < end else { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        _ = await playback.render(seconds: 0.1)
        // Paused, so the allowed end is the playback byte plus `pauseCushion` and tells it apart from the run's start
        let allowedAfterSeek = await playback.state { engine -> Int64 in
            engine.heard?.loader.setPaused(true)
            engine.heard?.seek(to: Double(later.frame + 12_000) / Fixtures.rate)
            return engine.heard?.loader.pace.allowedEnd() ?? 0
        }
        #expect(allowedAfterSeek > later.offset + StreamLoader.pauseCushion, "seek inside active run updates playbackByte from run packets")
    }

    @Test func aPausedSeekUsesBytesReceivedSinceTheLastRender() async throws {
        let (file, first, later, end) = try seekRun()
        let folder = TempDirectory()
        let item = try AudioItem.fixture("one", length: file.count)
        let loader = try StreamLoader(item: item, cache: AudioCache(.init(directory: folder.url, limit: 0)), paced: true)
        let track = Track(item: item, loader: loader, startAt: Double(first.frame + 24_000) / Fixtures.rate, announcesStart: false)
        var allowed: Int64?
        let result = await loader.run(source: MemoryByteSource(files: ["one": file]), onBytes: { bytes in
            track.receive(bytes)
            if loader.readPosition == 0, allowed == nil { _ = track.supply() }
        }, onElsewhere: {
            // Keep the renderer still as the rest of the run arrives.
            guard allowed == nil, loader.runEnd(from: first.offset) >= end else { return }
            loader.setPaused(true)
            track.seek(to: Double(later.frame + 12_000) / Fixtures.rate)
            allowed = loader.pace.allowedEnd()
            loader.setPaced(false)
        })
        #expect(result == nil)
        let afterSeek = try #require(allowed)
        #expect(afterSeek > later.offset + StreamLoader.pauseCushion)
    }

    @Test func packetIndexCheckpointsRemoveLastAndOffsetSearch() throws {
        var index = PacketIndex(firstFrame: 100)
        // The uniform prefix ends off a checkpoint boundary.
        var expectedStart: Int64 = 100
        var starts: [Int64] = []
        for i in 0..<560 {
            let frames = i < 260 ? 960 : (400 + (i % 7) * 113)
            starts.append(expectedStart)
            try index.append(offset: Int64(i * 100), size: 80, frames: frames)
            expectedStart += Int64(frames)
        }
        #expect(index.count == 560 && index.frames == expectedStart - 100)
        for probe in [0, 1, 255, 256, 259, 260, 300, 511, 512, 559] {
            let found = index.packet(holding: starts[probe])
            #expect(found?.index == probe && found?.start == starts[probe])
            #expect(index.start(of: probe) == starts[probe])
            #expect(index.index(ofOffset: UInt32(probe * 100)) == probe)
        }
        #expect(index.start(of: -1) == 100)
        #expect(index.start(of: 560) == expectedStart)
        #expect(index.packet(holding: 99) == nil && index.packet(holding: expectedStart) == nil)
        #expect(index.index(ofOffset: 99_999) == nil)

        // Pop across a checkpoint, then down to empty
        for _ in 0..<50 { index.removeLast() }
        #expect(index.count == 510 && index.start(of: 509) == starts[509])
        #expect(index.packet(holding: starts[509])?.index == 509)
        while index.count > 0 { index.removeLast() }
        #expect(index.frames == 0 && index.start(of: 0) == 100 && index.packet(holding: 100) == nil)

        // Unordered offset fallback still locates packets accurately
        try index.append(offset: 500, size: 40, frames: 960)
        try index.append(offset: 200, size: 40, frames: 960)
        #expect(index.index(ofOffset: 200) == 1 && index.index(ofOffset: 500) == 0)
    }

    @Test func packetIndexRebuildsTheVariableSuffixAfterDamage() throws {
        var index = PacketIndex(firstFrame: 77)
        for i in 0..<37 { try index.append(offset: Int64(i), size: 1, frames: 960) }
        for pass in 0..<2 {
            var frame = index.firstFrame + index.frames
            let prefix = index.count
            for i in 0..<100 {
                let frames = 120 * (1 + (i + pass) % 5)
                try index.append(offset: Int64(prefix + i), size: 1, frames: frames)
                let found = index.packet(holding: frame + Int64(frames) - 1)
                #expect(found?.index == prefix + i && found?.start == frame)
                #expect(index.start(of: prefix + i) == frame)
                frame += Int64(frames)
            }
            let snapshot = index
            for _ in 0..<101 { index.removeLast() }
            #expect(index.count == prefix - 1 && index.packet(holding: index.firstFrame + index.frames) == nil)
            try index.append(offset: Int64(prefix - 1), size: 1, frames: 960)
            #expect(snapshot.packet(holding: frame - 1)?.index == prefix + 99)
        }
    }
}
