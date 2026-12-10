import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

struct LyricsCacheTests {
    private func makeCache(limit: Int = LyricsCache.limit) -> (LyricsCache, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ytm-lyrics-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        return (LyricsCache(directory: dir, limit: limit), dir)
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

    @Test func legacyEntriesWithoutWordsCheckedDecodeAsCheckedAndGenerationPreventsClobbering() async throws {
        let (cache, dir) = makeCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        struct LegacyEntry: Encodable {
            let lyrics: Lyrics?
            let picked: LyricsPick
            let saved: Date
        }
        let lyrics = Lyrics(lines: ["legacy"], starts: [1])
        let legacyJSON = try JSONEncoder().encode(LegacyEntry(lyrics: lyrics, picked: LyricsPick(), saved: .now))
        try legacyJSON.write(to: dir.appending(path: "old"))
        let read = await cache.readEntry("old", picked: LyricsPick(), wordsPreferred: true)
        #expect(read?.lyrics == lyrics && read?.wordsChecked == true, "legacy entries default to wordsChecked true")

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

    @MainActor
    @Test func liveActivityFetchUpgradesToWordSyncedWithoutPoisoningDownloadsOrDiskTTL() async throws {
        let first = await started()
        let lineSynced = Lyrics(lines: ["la"], starts: [1], source: "Source: YouTube")
        let wordSynced = Lyrics(
            lines: ["la"], starts: [1], words: [[Lyrics.Word(text: "la", start: 1, end: 2)]], source: "Source: KuGou"
        )
        first.music.set {
            $0.lyrics["a"] = lineSynced
            $0.wordLyrics["a"] = wordSynced
        }
        first.player.downloads.index.singles = [song("a")]
        first.player.downloads.index.songs = ["a": DownloadedSong(track: song("a"), stream: FakeMusic.stream("a"), added: .now)]

        // Lock Screen feed fetches with wordsPreferred false, never poisoning downloads.lyrics
        first.player.feedsLyrics = true
        await first.play(songs("a"))
        await first.player.lyricsLoad?.value
        #expect(first.player.lyrics == .loaded(lineSynced))
        #expect(first.player.lyricsCache.peek("a")?.wordsChecked == false)
        #expect(await first.player.downloads.lyrics.read("a") == nil, "line-only Live Activity fetch never persisted to downloads")

        // Wait for disk cache write with wordsChecked false
        for _ in 0..<200 {
            if await first.player.lyricsDiskCache.readEntry("a", picked: LyricsPick(), wordsPreferred: false) != nil { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let diskBefore = await first.player.lyricsDiskCache.readEntry("a", picked: LyricsPick(), wordsPreferred: false)
        #expect(diskBefore?.wordsChecked == false)
        #expect(await first.player.lyricsDiskCache.readEntry("a", picked: LyricsPick(), wordsPreferred: true) == nil)

        // Opening the Lyrics panel upgrades the playing track in place to word-synced
        first.player.showsLyrics = true
        await first.player.lyricsLoad?.value
        #expect(first.player.lyrics == .loaded(wordSynced))
        #expect(first.player.lyricsCache.peek("a")?.wordsChecked == true)
        #expect(await first.player.downloads.lyrics.read("a") == .some(wordSynced))
        let calls = first.music.state.withLock(\.lyricsCalls)
        #expect(calls.map(\.wordsPreferred) == [false, true])

        // Wait for upgraded disk write, then relaunch and confirm cache hit does NOT rewrite saved timestamp
        for _ in 0..<200 {
            if await first.player.lyricsDiskCache.readEntry("a", picked: LyricsPick(), wordsPreferred: true)?.lyrics == wordSynced { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let savedAt = try #require(await first.player.lyricsDiskCache.readEntry("a", picked: LyricsPick(), wordsPreferred: true)?.saved)
        try await Task.sleep(for: .milliseconds(25))

        let second = await started(Rig(store: first.store))
        second.player.showsLyrics = true
        await second.play(songs("a"))
        await second.player.lyricsLoad?.value
        await second.yieldToTasks()
        let savedAfter = try #require(await second.player.lyricsDiskCache.readEntry("a", picked: LyricsPick(), wordsPreferred: true)?.saved)
        #expect(savedAfter == savedAt, "disk cache hit never rewrites file or resets TTL")
        #expect(!second.music.calls.contains("lyrics a"))
    }
}
