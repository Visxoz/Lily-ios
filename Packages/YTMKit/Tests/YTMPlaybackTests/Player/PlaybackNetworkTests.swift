import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct PlaybackNetworkTests {
    @Test func nextTakesAReadyStreamOnTheSameTurnAsGapless() async {
        let rig = await started().play(songs("a", "b"))
        rig.audio.currentTime = 190
        rig.player.onTick()
        rig.player.next()
        #expect(rig.playing?.id.hasPrefix("b#") == true)
        await rig.settle()
        #expect(rig.music.calls.filter { $0 == "stream b" }.count == 1)
    }

    @Test func aSeekBeforePrefetchStillLetsNextJoinTheRequest() async throws {
        let rig = await started()
        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        rig.music.set { $0.held = ["b"] }
        defer { rig.music.release("b") }
        await rig.play(songs("a", "b"))
        rig.audio.currentTime = 190
        rig.player.onTick()
        let pending = try #require(rig.player.prefetcher.pendingTask("b"))
        rig.player.next()
        #expect(!pending.isCancelled)
        #expect(!rig.player.prefetcher.isPending("b"), "playback took the request")
        rig.music.release("b")
        await rig.settle()
        #expect(rig.playing?.id.hasPrefix("b#") == true)
        #expect(rig.music.calls.filter { $0 == "stream b" }.count == 1)
        #expect(rig.audio.next == nil)
        #expect(rig.audio.warmed.isEmpty)
    }

    @Test func editingFurtherDownKeepsTheOriginalPrefetchDeadline() async throws {
        let rig = await started()
        rig.player.prefetchDelay = .seconds(30)
        rig.player.play(songs("a", "b", "c", "d"))
        await rig.player.resolving?.value
        rig.player.handle(.started(id: try #require(rig.playing?.id)))
        defer { rig.player.stop() }
        let first = try #require(rig.player.prefetchPending?.task)
        rig.player.moveQueue(fromOffsets: [3], toOffset: 2)
        #expect(!first.isCancelled && rig.player.prefetchPending?.task == first)
        rig.player.moveQueue(fromOffsets: [2], toOffset: 1)
        #expect(first.isCancelled && rig.player.prefetchPending?.id == "d")
    }

    @Test func meteredPlaybackWaitsUntilTheGaplessDeadline() async {
        let rig = await started()
        rig.player.downloads.follow(online: true, metered: true)
        rig.player.showsLyrics = true
        await rig.play(songs("a", "b"))
        #expect(!rig.music.calls.contains { $0.hasSuffix(" b") })
        #expect(rig.audio.warmed.isEmpty)
        await rig.tick(at: 190)
        #expect(rig.audio.next?.id.hasPrefix("b#") == true)
        #expect(rig.music.calls.filter { $0.hasSuffix(" b") } == ["stream b"])
    }

    @Test func aPremiumWarmUpWaitsForUnrestrictedWiFi() async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        await rig.player.start()
        await rig.untilReleased()
        rig.player.downloads.follow(online: true, metered: true)
        await rig.settle()
        #expect(!rig.music.calls.contains("prepare"))
        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        await rig.settle()
        #expect(!rig.music.calls.contains("prepare"))
        rig.player.downloads.follow(online: true, metered: false)
        await rig.settle()
        #expect(rig.music.calls.filter { $0 == "prepare" }.count == 1)
    }

    @Test func lowDataStillPlaysTheSavedVersionWithoutAnOnlineLookup() async {
        let rig = await started()
        rig.player.downloads.follow(online: true, metered: true, constrained: true)
        rig.player.pickVersion(song("v", video: true), for: song("b"))
        await rig.play(songs("a", "b"))
        await rig.tick(at: 183)
        await rig.tick(at: 190)
        #expect(rig.audio.next?.id.hasPrefix("v#") == true)
        #expect(rig.music.calls.filter { $0.hasSuffix(" v") } == ["stream v"])
        #expect(!rig.music.calls.contains("stream b"))
    }

    @Test func mobileDataLooksForTheSongVersionJustInTime() async {
        let rig = await started()
        rig.player.downloads.follow(online: true, metered: true)
        rig.music.set { $0.songVersions["v"] = song("s") }
        await rig.play([song("a"), song("v", video: true)])
        await rig.tick(at: 150)
        #expect(!rig.music.calls.contains("version v"))
        rig.tick(through: 182...184)
        await rig.settle()
        await rig.tick(at: 190)
        #expect(rig.audio.next?.id.hasPrefix("s#") == true)
        #expect(rig.music.calls.filter { $0.hasSuffix(" v") } == ["version v"])
        #expect(rig.music.calls.filter { $0.hasSuffix(" s") } == ["stream s"])
        #expect(rig.audio.warmed.isEmpty)
    }

    @Test func aFailedVersionCheckIsNotRepeatedOnEachTick() async {
        let rig = await started()
        rig.player.downloads.follow(online: true, metered: true)
        rig.music.set { $0.failing = ["version v"] }
        await rig.play([song("a"), song("v", video: true)])
        for second in 182...185 { await rig.tick(at: Double(second)) }
        #expect(rig.audio.next?.id.hasPrefix("v#") == true)
        #expect(rig.music.calls.filter { $0.hasSuffix(" v") } == ["version v", "stream v"])
    }

    @Test func switchingToMeteredStopsSpeculationAndWiFiRestartsIt() async throws {
        let rig = await started()
        rig.music.set { $0.held = ["b", "lyrics b"] }
        defer {
            rig.music.release("b")
            rig.music.release("lyrics b")
        }
        rig.player.showsLyrics = true
        await rig.play(songs("a", "b"))
        let stream = try #require(rig.player.prefetcher.pendingTask("b"))
        let lyrics = try #require(rig.player.lyricsAhead["b"])
        rig.player.downloads.follow(online: true, metered: true)
        await rig.settle()
        #expect(stream.isCancelled && lyrics.task.isCancelled)
        rig.music.release("b")
        rig.music.release("lyrics b")
        await rig.settle()
        #expect(rig.audio.warmed.isEmpty && !rig.player.prefetcher.has("b"))
        rig.player.downloads.follow(online: true, metered: false)
        await rig.settle()
        #expect(rig.player.prefetcher.has("b"))
        #expect(rig.audio.warmed.count == 1)
    }

    @Test func lowDataCancelsAutomixRequestsWithoutDroppingLocalTimings() async throws {
        let rig = await started()
        rig.settings.value.automix = true
        rig.player.apply(rig.settings.value)
        rig.music.set { $0.held = ["sung a"] }
        defer { rig.music.release("sung a") }
        rig.player.downloads.lyrics.save(Lyrics(lines: ["hello"], starts: [2]), for: "b")
        _ = await rig.player.downloads.lyrics.read("b")
        await rig.play([song("a", album: "x"), song("b", album: "y")])
        try await waitFor { rig.music.calls.contains("sung a") }
        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        await rig.settle()
        rig.music.release("sung a")
        try await waitFor {
            rig.music.calls.contains("cancelled sung a") && rig.player.sung(for: .automix, next: "b").next != nil
        }
        #expect(rig.player.sung(for: .automix, next: "b").next == [2..<7])
        rig.player.downloads.follow(online: true, metered: false)
        try await waitFor { rig.music.calls.filter { $0 == "sung a" }.count >= 2 }
        await rig.settle()
        #expect(rig.music.calls.filter { $0 == "sung a" }.count == 2)
        #expect(!rig.music.calls.contains("sung b"))
    }

    @Test func stoppingDropsAStreamStillBeingPrepared() async throws {
        let rig = await started()
        rig.music.set { $0.held = ["b"] }
        defer { rig.music.release("b") }
        await rig.play(songs("a", "b"))
        let request = try #require(rig.player.prefetcher.pendingTask("b"))
        rig.player.stop()
        #expect(request.isCancelled && !rig.player.prefetcher.isPending("b"))
        rig.music.release("b")
        await rig.settle()
        #expect(!rig.player.prefetcher.has("b") && rig.audio.warmed.isEmpty)
    }

    @Test func changingAccountDropsTheQueuedStreamAsWellAsTheCache() async {
        let rig = await started().play(songs("a", "b"))
        await rig.tick(at: 190)
        #expect(rig.audio.next != nil)
        rig.music.set { $0.signedIn = true }
        await rig.player.accountDidChange()
        #expect(rig.audio.next == nil && !rig.player.prefetcher.has("b"))
        rig.player.next()
        await rig.settle()
        #expect(rig.music.calls.contains("premium b"))
    }

    @Test func endOfSongDefersTheNextStreamLyricsAndRadio() async {
        let rig = await started()
        rig.player.setSleepTimer(.endOfSong)
        rig.player.showsLyrics = true
        await rig.play(songs("a", "b"))
        await rig.tick(at: 190)
        #expect(!rig.music.calls.contains { $0.hasSuffix(" b") })
        #expect(rig.audio.warmed.isEmpty)
        rig.player.setSleepTimer(nil)
        await rig.settle()
        #expect(rig.music.calls.contains("stream b"))
        #expect(rig.audio.warmed.count == 1)
        rig.player.setSleepTimer(.endOfSong)
        await rig.play(songs("z"))
        await rig.tick(at: 190)
        #expect(!rig.music.calls.contains("radio z"))
    }
}
