import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

struct SongVersionTests {
    @Test func evictsLeastRecentlyUsedEntryPastLimitWhileKeepingPending() {
        var versions = SongVersionSwapper()
        let startedV = versions.beginLookup("v")
        #expect(startedV)
        let repeatedV = versions.beginLookup("v")
        #expect(!repeatedV, "under way")
        versions.found(song("s"), for: "v")
        #expect(versions.knownSong(for: "v")?.id == "s")
        let startedPending = versions.beginLookup("pending")
        #expect(startedPending)
        for index in 1..<SongVersionSwapper.limit { versions.found(nil, for: "p\(index)") }
        #expect(versions.hasKnown(for: "v"), "full, but not past the limit")
        versions.found(song("n"), for: "new")
        #expect(!versions.hasKnown(for: "v"), "past the limit, the oldest finished entry goes")
        #expect(versions.hasKnown(for: "p1"))
        #expect(versions.persisted.count == SongVersionSwapper.limit)
        let repeatedPending = versions.beginLookup("pending")
        #expect(!repeatedPending, "pending ones stay")
    }

    @Test func mergingAFullFileKeepsThisLaunchsEntriesAndTheNewestSaved() {
        var versions = SongVersionSwapper()
        versions.found(song("now"), for: "v0")
        versions.found(song("s"), for: "v")
        let saved = (0..<SongVersionSwapper.limit).map { index in
            ("v\(index)", SongVersionSwapper.PersistedEntry(song: nil, used: Date(timeIntervalSince1970: Double(index))))
        }
        versions.mergeLoaded(Dictionary(uniqueKeysWithValues: saved))
        #expect(versions.persisted.count == SongVersionSwapper.limit)
        #expect(versions.knownSong(for: "v0")?.id == "now", "this launch's answer wins")
        #expect(versions.knownSong(for: "v")?.id == "s")
        #expect(!versions.hasKnown(for: "v1"), "the oldest saved one goes")
        #expect(versions.hasKnown(for: "v2"))
    }

    @Test func touchingAHotEntryKeepsItAheadOfLRUEviction() {
        var versions = SongVersionSwapper()
        versions.found(song("s0"), for: "v0")
        versions.found(song("s1"), for: "v1")
        _ = versions.touchingSong(for: "v0")
        for index in 2..<SongVersionSwapper.limit {
            versions.found(song("s\(index)"), for: "v\(index)")
        }
        versions.found(song("sNew"), for: "vNew")
        #expect(versions.knownSong(for: "v0")?.id == "s0", "touched entry survived")
        #expect(versions.knownSong(for: "v1") == nil, "oldest untouched entry evicted")
    }

    @MainActor
    @Test func persistsSwapsToDiskAcrossLaunches() async {
        let first = await started()
        first.music.set { $0.songVersions["v"] = song("s") }
        await first.play([song("a"), song("v", video: true)])
        #expect(first.music.calls.contains("version v"))
        first.player.persistSession()

        let second = await started(Rig(store: first.store))
        await second.play([song("a"), song("v", video: true)])
        #expect(!second.music.calls.contains("version v"), "restored from Caches/song-versions.json with zero searches")
        #expect(second.player.queue.items.map(\.id) == ["a", "s"])
    }

    @MainActor
    @Test func rapidQueueChangeCancelsPriorVersionLookupWithoutCachingNegative() async throws {
        let rig = await started()
        rig.music.set {
            $0.held = ["version v1"]
            $0.songVersions["v2"] = song("s2")
        }
        rig.player.play([song("a"), song("v1", video: true), song("v2", video: true)])
        await rig.player.resolving?.value
        await rig.soundStartsUnsettled()
        let firstLookup = try #require(rig.player.versionLookup)
        #expect(rig.player.versionLookupID == "v1")

        rig.player.moveQueue(fromOffsets: [2], toOffset: 1)
        #expect(firstLookup.isCancelled, "prior lookup cancelled when next track changes")
        var versions = rig.player.songVersions
        let mayLookAgain = versions.beginLookup("v1")
        #expect(mayLookAgain, "no longer pending")
        rig.music.release("version v1")
        await rig.settle()

        #expect(!rig.player.songVersions.hasKnown(for: "v1"), "cancelled lookup never cached as negative")
        #expect(rig.player.songVersions.knownSong(for: "v2")?.id == "s2")
        #expect(rig.player.versionLookup == nil, "cleared once finished")
    }

    @MainActor
    @Test func stopCancelsInFlightVersionLookup() async throws {
        let rig = await started()
        rig.music.set { $0.held = ["version v1"] }
        rig.player.play([song("a"), song("v1", video: true)])
        await rig.player.resolving?.value
        await rig.soundStartsUnsettled()
        let lookup = try #require(rig.player.versionLookup)

        rig.player.stop()
        #expect(lookup.isCancelled)
        #expect(rig.player.versionLookup == nil)
        var versions = rig.player.songVersions
        let mayLookAgain = versions.beginLookup("v1")
        #expect(mayLookAgain, "no longer pending")
        rig.music.release("version v1")
        await rig.yieldToTasks()
        #expect(!rig.player.songVersions.hasKnown(for: "v1"))
    }

    @MainActor
    @Test func transientNetworkFailureIsNotCachedAsNegativeWhileCleanMissPersists() async {
        let first = await started()
        first.music.set { $0.failing = ["version vFail"] }
        await first.play([song("a"), song("vFail", video: true)])
        #expect(first.music.calls.contains("version vFail"))
        #expect(!first.player.songVersions.hasKnown(for: "vFail"), "thrown network error is not cached as negative")
        #expect(first.player.songVersions.persisted["vFail"] == nil)
        #expect(first.music.calls.contains("stream vFail"), "falls back to video while search failed")

        first.music.set {
            $0.failing = []
            $0.songVersions["vFail"] = song("sRecovered")
        }
        await first.play([song("b"), song("vFail", video: true)])
        #expect(first.player.queue.items.map(\.id) == ["b", "sRecovered"])

        await first.play([song("c"), song("vNone", video: true)])
        #expect(first.player.songVersions.hasKnown(for: "vNone"))
        #expect(first.player.songVersions.persisted["vNone"] != nil)
        first.player.persistSession()

        let second = await started(Rig(store: first.store))
        await second.play([song("c"), song("vNone", video: true)])
        #expect(!second.music.calls.contains("version vNone"), "confirmed clean miss persisted across relaunch")
    }

    @MainActor
    @Test func prefetchSongVersionJoinsInFlightGuessAndFeedsResolvedDurationToLyrics() async {
        let rig = await started()
        let undatedSong = Track(id: "s", title: "Song s", duration: nil)
        rig.music.set {
            $0.songVersions["v"] = undatedSong
            $0.held = ["s"]
        }
        rig.player.downloads.setOnScreen(true)
        rig.player.showsLyrics = true
        rig.player.warmGuess(undatedSong)
        await rig.yieldToTasks()
        #expect(rig.player.prefetcher.isPending("s"))

        await rig.play([song("a"), song("v", video: true)])
        #expect(rig.player.queue.items.map(\.id) == ["a", "v"], "still waiting on s to finish")
        rig.music.release("s")
        await rig.settle()
        await rig.yieldToTasks()

        #expect(rig.player.queue.items.map(\.id) == ["a", "s"], "swapped once joined pendingTask landed")
        #expect(rig.music.calls.filter { $0 == "stream s" }.count == 1, "joined existing resolve without duplicate")
        let lyricsCall = rig.music.state.withLock(\.lyricsCalls).first { $0.id == "s" }
        #expect(lyricsCall?.duration == 200, "stream stored before putSongVersion so prefetchLyrics sees stream.duration")
    }
}
