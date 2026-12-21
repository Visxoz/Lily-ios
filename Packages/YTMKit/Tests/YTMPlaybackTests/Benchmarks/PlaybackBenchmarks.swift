import Foundation
import Observation
import Testing
@testable import YTMAudio
@testable import YTMCore
import struct YTMCore.Track
@testable import YTMPlayback

/// Deterministic playback timing helper, 1-iteration smoke pass unless `YTM_BENCH=1`
private enum PlaybackBench {
    static let full = ProcessInfo.processInfo.environment["YTM_BENCH"] == "1"

    @inline(never)
    static func sink(_ value: UInt64) -> UInt64 {
        value
    }

    @discardableResult
    static func run(
        _ name: String, warmup: Int = 4, samples: Int = 21, batch: Int = 1,
        unit: String = "op", _ body: () -> UInt64
    ) -> UInt64 {
        let warmups = full ? warmup : 0
        let rounds = full ? samples : 1
        let inner = full ? batch : 1
        var digest: UInt64 = 0
        for _ in 0..<warmups {
            for _ in 0..<inner { digest &+= body() }
        }
        var timings: [Double] = []
        timings.reserveCapacity(rounds)
        let clock = ContinuousClock()
        for _ in 0..<rounds {
            let started = clock.now
            for _ in 0..<inner { digest &+= body() }
            let elapsed = started.duration(to: clock.now)
            let parts = elapsed.components
            let us = Double(parts.seconds) * 1_000_000 + Double(parts.attoseconds) / 1_000_000_000_000
            timings.append(us / Double(inner))
        }
        return report(name, timings, batch: inner, unit: unit, digest: digest)
    }

    static func report(_ name: String, _ timings: [Double], batch: Int, unit: String, digest: UInt64) -> UInt64 {
        guard !timings.isEmpty else {
            Issue.record("No timing samples for \(name)")
            return 0
        }
        let sorted = timings.sorted()
        let median = sorted[sorted.count / 2]
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
        let lowest = sorted[0]
        let finalDigest = sink(digest)
        if full {
            let rate = median > 0 ? 1_000_000 / median : 0
            print(
                String(
                    format: "[BENCH] YTMPlayback/%@ | n=%dx%d | median=%.2f us | p95=%.2f us | min=%.2f us | rate=%.1f %@/s | chk=%llu",
                    name, timings.count, batch, median, p95, lowest, rate, unit, finalDigest
                )
            )
        }
        return finalDigest
    }

    static func tracks(count: Int, prefix: String = "q") -> [Track] {
        var list: [Track] = []
        list.reserveCapacity(count)
        for i in 0..<count {
            list.append(Track(
                id: String(format: "%@%07d", prefix, i),
                title: "Queue Song \(i)",
                artists: [ArtistRef(id: "UC\(i % 80)", name: "Artist \(i % 80)")],
                album: AlbumRef(id: "MPREb_\(i % 200)", name: "Album \(i % 200)"),
                duration: 180 + (i % 90)
            ))
        }
        return list
    }

    static func downloads(_ tracks: [Track]) -> DownloadIndex {
        let songs = Dictionary(uniqueKeysWithValues: tracks.enumerated().map { offset, track in
            let date = Date(timeIntervalSinceReferenceDate: Double(offset))
            return (track.id, DownloadedSong(track: track, stream: FakeMusic.stream(track.id), added: date))
        })
        return DownloadIndex(songs: songs, singles: tracks)
    }
}

@Suite(.serialized) struct PlaybackBenchmarks {
    @Test(.timeLimit(.minutes(1))) @MainActor func adoptingABatchWithDownloadsOpen() async throws {
        let existing = PlaybackBench.tracks(count: PlaybackBench.full ? 2_000 : 20)
        let additions = PlaybackBench.tracks(count: PlaybackBench.full ? 100 : 4, prefix: "add")
        let index = PlaybackBench.downloads(existing)
        var records: [String: Data] = [:]
        for track in additions {
            var stream = FakeMusic.stream(track.id)
            stream.asked = StreamAsk(quality: .normal, premiumPath: false)
            records["\(track.id)-251"] = try JSONEncoder().encode(stream)
        }
        var timings: [Double] = []
        var digest: UInt64 = 0
        for iteration in 0..<(PlaybackBench.full ? 9 : 1) {
            let rig = await started()
            rig.music.set { $0.unreachable = true }
            rig.audio.cached = records
            let downloads = rig.player.downloads
            downloads.adoptCached = { _, _ in true }
            downloads.index = index
            downloads.reconcile()
            _ = downloads.page
            let start = ContinuousClock.now
            downloads.download(additions)
            // As the open page does, materialise revisions as they arrive, including the final one
            for await active in Observations({ _ = downloads.revision; return downloads.isActive }) {
                _ = downloads.page
                if !active { break }
            }
            let saves = DispatchGroup()
            rig.store.finishSaves(in: saves)
            await withCheckedContinuation { done in saves.notify(queue: .main) { done.resume() } }
            let elapsed = start.duration(to: .now).components
            if !PlaybackBench.full || iteration >= 2 {
                timings.append(Double(elapsed.seconds) * 1_000_000 + Double(elapsed.attoseconds) / 1_000_000_000_000)
            }
            let tracks = try #require(downloads.page?.headerTracks)
            #expect(tracks.count == existing.count + additions.count)
            #expect(Set(tracks.prefix(additions.count).map(\.id)) == Set(additions.map(\.id)))
            #expect(!rig.music.calls.contains { $0.hasPrefix("stream") || $0.hasPrefix("premium") })
            digest &+= UInt64(tracks.count)
        }
        _ = PlaybackBench.report("downloads_adopt_100_showing_2000", timings, batch: 1, unit: "batch", digest: digest)
    }

    @MainActor @Test func maintainingDownloads() {
        let rig = Rig()
        let downloads = rig.player.downloads
        let tracks = PlaybackBench.tracks(count: PlaybackBench.full ? 5_000 : 50)
        downloads.index = PlaybackBench.downloads(tracks)
        downloads.reconcile()
        // Audio and lyrics completions both check the queue without changing the requested library
        PlaybackBench.run("downloads_reconcile_5000", batch: 100) {
            downloads.reconcile()
            return UInt64(downloads.revision)
        }
        PlaybackBench.run("downloads_rebuild_page_5000") {
            downloads.revision += 1
            return UInt64(downloads.page?.headerTracks.count ?? 0)
        }
        #expect(downloads.page?.headerTracks == Array(tracks.reversed()))
    }

    @Test func offlineQueueCacheSearch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Shared leading characters make a linear scan look much slower than it is for real video IDs
        let count = PlaybackBench.full ? 500 : 10
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_".utf8)
        var seed: UInt64 = 67_132_747
        let ids = (0..<(2 * count)).map { _ in
            String(decoding: (0..<11).map { _ in
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                return alphabet[Int(seed >> 58)]
            }, as: UTF8.self)
        }
        try #require(Set(ids).count == ids.count)
        for id in ids.prefix(count) {
            let file = directory.appending(path: "\(id)-251")
            try Data(count: 1_000).write(to: file)
            AudioCache.keep(try JSONEncoder().encode(FakeMusic.stream(id)), on: file)
        }
        let audio = await AudioPlayer(
            output: .offline(sampleRate: 48_000), source: HTTPByteSource(), cache: .init(directory: directory, limit: .max)
        )
        var candidates = ids.dropFirst(count).enumerated().map { (entry: $0.offset, id: $0.element) }
        candidates.append((count, ids[0]))
        let clock = ContinuousClock()
        var timings: [Double] = []
        var digest: UInt64 = 0
        for sample in 0...(PlaybackBench.full ? 15 : 1) {
            let started = clock.now
            let hit = await PlayerController.firstCachedEntry(in: candidates, audio: audio, lossless: false)
            let elapsed = started.duration(to: clock.now).components
            #expect(hit == count)
            // The first search also waits for the engine's initial directory scan
            if sample == 0 { continue }
            timings.append(Double(elapsed.seconds) * 1_000_000 + Double(elapsed.attoseconds) / 1_000_000_000_000)
            digest &+= UInt64(hit ?? 0)
        }
        _ = PlaybackBench.report("offline_queue_cache_search_500", timings, batch: 1, unit: "search", digest: digest)
    }

    @Test func queueAdvanceWithUpNext2000() {
        var queue = Queue<Track>(seed: 42)
        queue.set(items: PlaybackBench.tracks(count: 2_000), start: 0, shuffle: false)
        let digest = PlaybackBench.run("queue_advance_with_up_next_2000", batch: 64, unit: "skip") {
            // Up Next keeps the previous entries alive until the list redraws
            withExtendedLifetime(queue.entries) {
                let next = queue.advance(user: true, repeat: .all)
                return UInt64(next?.id.utf8.count ?? 0)
            }
        }
        #expect(digest > 0)
    }

    @Test func queueSetShuffleUnshuffle2000() {
        let items = PlaybackBench.tracks(count: 2_000)
        let digest = PlaybackBench.run("queue_set_shuffle_unshuffle_2000", samples: 15, batch: 1, unit: "cycle") {
            var queue = Queue<Track>(seed: 42)
            queue.set(items: items, start: 0, shuffle: true)
            queue.setShuffle(false)
            queue.setShuffle(true)
            return UInt64(queue.count &+ queue.revision &+ (queue.current?.title.count ?? 0))
        }
        #expect(digest > 0)
    }

    @Test func queueEdits2000() {
        let items = PlaybackBench.tracks(count: 2_000)
        let digest = PlaybackBench.run("queue_edits_2000", samples: 21, batch: 5, unit: "batch") {
            var queue = Queue<Track>(seed: 42)
            queue.set(items: items, start: 10, shuffle: false)
            _ = queue.playNextMany([50, 120, 400, 999])
            _ = queue.move(fromOffsets: IndexSet([20, 21, 22]), toOffset: 600)
            _ = queue.removeMany([100, 200, 300, 400, 500])
            return UInt64(queue.count &+ queue.queuedEnd &+ queue.revision)
        }
        #expect(digest > 0)
    }

    @Test func smartShuffleTopUp1000() {
        let items = PlaybackBench.tracks(count: 1_000, prefix: "own")
        let pool = PlaybackBench.tracks(count: 80, prefix: "rec")
        let recent = (0..<100).map { String(format: "old%07d", $0) }
        let blocked = Blocked(
            artists: (0..<50).map { ArtistRef(id: "UC\($0)", name: "Artist \($0)") },
            songs: Set((0..<50).map { String(format: "rec%07d", $0) })
        )
        let digest = PlaybackBench.run("smartshuffle_topup_1000", samples: 21, batch: 5, unit: "topup") {
            var queue = Queue<Track>(seed: 7)
            queue.set(items: items, start: 0, shuffle: true)
            var smart = SmartShuffle()
            let seed1 = smart.topUp(&queue, recent: recent, blocked: blocked)
            let added = smart.receive(pool, generation: smart.generation, blocked: blocked)
            let seed2 = smart.topUp(&queue, recent: recent, blocked: blocked)
            return UInt64(queue.count &+ (added ? 1 : 0) &+ (seed1?.count ?? 0) &+ (seed2?.count ?? 0))
        }
        #expect(digest > 0)
    }
}
