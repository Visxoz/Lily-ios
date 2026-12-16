import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

struct LyricsCacheTests {
    private func makeCache(limit: Int = LyricsCache.limit) -> (LyricsCache, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ytm-lyrics-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        return (LyricsCache(directory: dir, limit: limit), dir)
    }

    @Test func clearingEmptiesTheFolderButStillRefusesAnOlderSave() async {
        let (cache, dir) = makeCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lyrics = Lyrics(lines: ["la"], starts: [1])
        await cache.save(lyrics, for: "a", picked: LyricsPick(), generation: 2)
        #expect(await cache.bytes() > 0)

        await cache.clear()
        #expect(await cache.bytes() == 0)
        #expect(await cache.read("a", picked: LyricsPick()) == nil)
        await cache.save(lyrics, for: "a", picked: LyricsPick(), generation: 1)
        #expect(await cache.read("a", picked: LyricsPick()) == nil, "a stale save landing after the clear is refused")
        await cache.save(lyrics, for: "a", picked: LyricsPick(), generation: 3)
        #expect(await cache.read("a", picked: LyricsPick()) != nil)
    }

    @Test func persistsHitsAndMissesHonouringTTLsAndPicks() async {
        let (cache, dir) = makeCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let lyrics = Lyrics(lines: ["la"], starts: [1])
        let automatic = LyricsPick()

        await cache.save(lyrics, for: "a", picked: automatic, now: start)
        await cache.save(nil, for: "m", picked: automatic, now: start)

        // Fresh hit and fresh miss both read back
        #expect(await cache.read("a", picked: automatic, now: start.addingTimeInterval(29 * 24 * 60 * 60)) == .some(lyrics))
        #expect(await cache.read("m", picked: automatic, now: start.addingTimeInterval(6 * 24 * 60 * 60)) == .some(nil))

        // Timing tweak doesn't invalidate cache, source or wrong-site change does
        #expect(await cache.read("a", picked: LyricsPick(tenths: 5), now: start) == .some(lyrics))
        #expect(await cache.read("a", picked: LyricsPick(source: .kugou), now: start) == nil)
        #expect(await cache.read("a", picked: LyricsPick(wrong: [.youtube]), now: start) == nil)

        // Miss expires after 7 days, hit expires after 30 days
        #expect(await cache.read("m", picked: automatic, now: start.addingTimeInterval(7 * 24 * 60 * 60 + 1)) == nil)
        #expect(await cache.read("a", picked: automatic, now: start.addingTimeInterval(30 * 24 * 60 * 60 + 1)) == nil)
    }

    @Test func evictsOldestFilesPastBoundedLRULimit() async {
        let (cache, dir) = makeCache(limit: 2)
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let lyrics = Lyrics(lines: ["la"])
        let pick = LyricsPick()

        await cache.save(lyrics, for: "a", picked: pick, now: start)
        await cache.save(lyrics, for: "b", picked: pick, now: start.addingTimeInterval(10))
        // Touch `a` so `b` becomes least recently used
        _ = await cache.read("a", picked: pick, now: start.addingTimeInterval(20))
        await cache.save(lyrics, for: "c", picked: pick, now: start.addingTimeInterval(30))

        #expect(await cache.read("a", picked: pick, now: start.addingTimeInterval(40)) == .some(lyrics))
        #expect(await cache.read("c", picked: pick, now: start.addingTimeInterval(40)) == .some(lyrics))
        #expect(await cache.read("b", picked: pick, now: start.addingTimeInterval(40)) == nil, "oldest untouched file evicted")
    }

    @Test func evictionUsesFilesStillOnDiskAndHonoursBackdatedWrites() async throws {
        let (cache, dir) = makeCache(limit: 2)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pick = LyricsPick()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func save(_ id: String, _ offset: Double) async {
            await cache.save(nil, for: id, picked: pick, now: start.addingTimeInterval(offset))
        }
        await save("a", 1)
        await save("b", 2)
        try FileManager.default.removeItem(at: dir.appending(path: "b"))
        await save("c", 3)
        await save("a", 4)
        await save("d", 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false)).sorted() == ["a", "c"])
        await cache.remove("a")
        await save("e", 5)
        await save("f", 6)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false)).sorted() == ["e", "f"])
    }

    @MainActor
    @Test func streamedLyricsSurviveRelaunchViaDiskCache() async {
        let first = await started()
        let words = Lyrics(lines: ["persisted"], starts: [2])
        first.music.set { $0.lyrics["a"] = words }
        first.player.showsLyrics = true
        await first.play(songs("a"))
        await first.player.lyricsLoad?.value
        for _ in 0..<200 {
            if await first.player.lyricsDiskCache.read("a", picked: LyricsPick()) != nil { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        let second = await started(Rig(store: first.store))
        second.player.showsLyrics = true
        await second.play(songs("a"))
        await second.player.lyricsLoad?.value
        #expect(second.player.lyrics == .loaded(words))
        #expect(!second.music.calls.contains("lyrics a"), "served from Caches/lyrics with zero network requests")
    }

    @Test func generationPreventsClobbering() async throws {
        let (cache, dir) = makeCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Monotonic generation ignores stale removes and stale saves
        let first = Lyrics(lines: ["first"])
        let second = Lyrics(lines: ["second"])
        await cache.save(second, for: "race", picked: LyricsPick(source: .kugou), generation: 2)
        await cache.remove("race", generation: 1)
        await cache.save(first, for: "race", picked: LyricsPick(), generation: 1)
        #expect(await cache.read("race", picked: LyricsPick(source: .kugou)) == .some(second), "newer save survives stale remove and save")

        await cache.remove("race", generation: 3)
        await cache.save(second, for: "race", picked: LyricsPick(source: .kugou), generation: 2)
        #expect(await cache.read("race", picked: LyricsPick(source: .kugou)) == nil, "stale save cannot undo newer remove")
    }

    @Test func forgottenGenerationsAreRefused() async throws {
        let (cache, dir) = makeCache(limit: 2)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Three songs' generations past a limit of two forget the oldest, so one as old can no longer be told stale
        for (at, id) in ["a", "b", "c"].enumerated() { await cache.remove(id, generation: UInt64(at + 1)) }
        let lyrics = Lyrics(lines: ["kept"])
        await cache.save(lyrics, for: "d", picked: LyricsPick(), generation: 1)
        #expect(await cache.read("d", picked: LyricsPick()) == nil, "a generation at or below the forgotten one is refused")
        await cache.save(lyrics, for: "d", picked: LyricsPick(), generation: 4)
        #expect(await cache.read("d", picked: LyricsPick()) == .some(lyrics))
    }

    @MainActor
    @Test func diskCacheHitNeverRewritesOrResetsTTL() async {
        let rig = await started()
        let lyrics = Lyrics(lines: ["la"], starts: [1])
        // Saved a minute short of expiry, so a rewrite on read would push it out
        let old = Date.now.addingTimeInterval(60 - LyricsCache.hitTTL)
        await rig.player.lyricsDiskCache.save(lyrics, for: "a", picked: LyricsPick(), now: old)
        rig.player.showsLyrics = true
        await rig.play(songs("a"))
        await rig.player.lyricsLoad?.value
        await rig.yieldToTasks()
        #expect(rig.player.lyrics == .loaded(lyrics))
        #expect(!rig.music.calls.contains("lyrics a"))
        let later = Date.now.addingTimeInterval(120)
        #expect(await rig.player.lyricsDiskCache.read("a", picked: LyricsPick(), now: later) == nil, "still expires on its old date")
    }
}
