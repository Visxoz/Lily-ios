import Foundation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

extension PlayerControllerTests {
    @Test func aQualityChangeDropsStreamsResolvedAhead() async {
        let rig = await started().play(songs("a", "b"))
        #expect(rig.player.prefetcher.has("b"))
        rig.settings.value.quality = .low
        rig.player.apply(rig.settings.value)
        #expect(!rig.player.prefetcher.has("b"), "resolved at the old quality")
    }

    @Test func aQualityChangeDropsAStreamStillResolvingAhead() async {
        let rig = await started()
        rig.music.set { $0.held = ["b"] }
        await rig.play(songs("a", "b"))
        rig.settings.value.quality = .low
        rig.player.apply(rig.settings.value)
        rig.music.release("b")
        await rig.settle()
        #expect(!rig.player.prefetcher.has("b"), "resolved at the old quality as it was")
        #expect(rig.audio.warmed.isEmpty)
    }

    @Test func aSkipDuringAPrefetchWaitsOnItRatherThanAskingAgain() async throws {
        let rig = await started()
        rig.music.set { $0.held = ["b"] }
        await rig.play(songs("a", "b", "c"))
        rig.player.next()
        await rig.yieldToTasks()
        rig.music.release("b")
        await rig.settle()
        #expect(rig.playing?.id.hasPrefix("b#") == true)
        #expect(rig.music.calls.filter { $0 == "stream b" }.count == 1)
        #expect(!rig.audio.warmed.contains { $0.id.hasPrefix("b#") }, "it plays rather than warms")
    }

    @Test func aQueueEditWhileTheNextSongIsQueuedResolvesNothingAgain() async throws {
        let rig = await started().play([song("a", album: "x", number: 1), song("b", album: "y", number: 1), song("c")])
        await rig.tick(at: 186)
        #expect(rig.audio.next?.id.hasPrefix("b#") == true)
        rig.player.removeFromQueue(atOffsets: [2])
        await rig.settle()
        #expect(rig.music.calls.filter { $0 == "stream b" }.count == 1, "the engine holds its stream")
    }

    @Test func aPrefetchLandingOnceTheSongIsNoLongerNextIsNotWarmed() async throws {
        let rig = await started()
        rig.music.set { $0.held = ["b"] }
        await rig.play(songs("a", "b", "c"))
        rig.player.moveQueue(fromOffsets: [2], toOffset: 1)
        await rig.yieldToTasks()
        rig.music.release("b")
        await rig.settle()
        #expect(rig.audio.warmed.map { $0.id.prefix(2) } == ["c#"], "the song next now is warmed, and stays so")
        #expect(rig.player.prefetcher.has("b"), "kept for when it comes up")
    }

    @Test func aCrossfadeChangeWhileTheNextSongQueuesQueuesItAgain() async throws {
        let rig = await started()
        rig.music.set { $0.held = ["b"] }
        await rig.play([song("a", album: "x", number: 1), song("b", album: "y", number: 1)])
        rig.audio.currentTime = 186
        rig.player.onTick()
        rig.settings.value.crossfade = true
        rig.player.apply(rig.settings.value)
        rig.music.release("b")
        await rig.settle()
        #expect(rig.audio.next == nil, "queued with the old setting, so dropped")
        rig.player.onTick()
        await rig.settle()
        #expect(rig.audio.next?.id.hasPrefix("b#") == true)
        #expect(rig.audio.nextTransition == .crossfade(6, .equalPower))
    }

    @Test func prefetchNextWaitsForSettleDelayAndCancelsOnSkip() async throws {
        let rig = await started()
        rig.player.prefetchDelay = .seconds(30)
        rig.player.play(songs("a", "b", "c"))
        await rig.yieldToTasks()
        if let id = rig.playing?.id { rig.player.handle(.started(id: id)) }
        await rig.yieldToTasks()
        #expect(!rig.music.calls.contains("stream b"), "waiting out skip-settle delay")
        #expect(rig.audio.warmed.isEmpty)

        rig.player.prefetchDelay = .zero
        rig.player.next()
        await rig.player.resolving?.value
        if let id = rig.playing?.id { rig.player.handle(.started(id: id)) }
        await rig.settle()
        #expect(rig.music.calls.filter { $0 == "stream b" }.count == 1, "b played on tap, never speculatively prefetched")
        #expect(rig.music.calls.contains("stream c"), "c prefetched once playback settled on b")
        #expect(rig.audio.warmed.map { $0.id.prefix(2) } == ["c#"])
    }

    @Test func prefetchNextIsSkippedInLowDataMode() async {
        let rig = await started()
        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        await rig.play(songs("a", "b"))
        #expect(!rig.music.calls.contains("stream b"))
        #expect(rig.audio.warmed.isEmpty)
        #expect(rig.player.artworkPrefetch == nil)
    }

    @Test func songVersionSwapCompletesBeforeTouchingVideoStreamLyricsOrSegments() async {
        let rig = await started()
        rig.music.set {
            $0.songVersions["v"] = song("s")
            $0.held = ["version v"]
            $0.lyrics["s"] = Lyrics(lines: ["song lyrics"])
            $0.lyrics["v"] = Lyrics(lines: ["video lyrics"])
            $0.segments["v"] = [SkipSegment(category: .musicOfftopic, start: 0, end: 15, length: nil)]
        }
        rig.player.showsLyrics = true
        rig.player.play([song("a"), song("v", video: true)])
        await rig.player.resolving?.value
        if let id = rig.playing?.id { rig.player.handle(.started(id: id)) }
        await rig.yieldToTasks()

        // While version lookup is in flight, zero speculative calls fire for the video
        #expect(!rig.music.calls.contains("stream v"))
        #expect(!rig.music.calls.contains("lyrics v"))
        #expect(!rig.music.calls.contains("segments v"))
        #expect(rig.audio.warmed.isEmpty)

        rig.music.release("version v")
        await rig.settle()
        await rig.yieldToTasks()
        #expect(!rig.music.calls.contains("stream v"), "video stream never resolved")
        #expect(!rig.music.calls.contains("lyrics v"), "video lyrics never fetched")
        #expect(!rig.music.calls.contains("segments v"), "video SponsorBlock never fetched")
        #expect(rig.music.calls.contains("stream s"), "audio-only song version resolved instead")
        #expect(rig.music.calls.contains("lyrics s"))
        #expect(rig.audio.warmed.map { $0.id.prefix(2) } == ["s#"])
    }

    @Test func songVersionFallbackPrefetchesVideoOnlyWhenNoSongVersionExists() async {
        let rig = await started()
        rig.music.set {
            $0.held = ["version v"]
            $0.segments["v"] = [SkipSegment(category: .musicOfftopic, start: 0, end: 15, length: nil)]
        }
        rig.player.play([song("a"), song("v", video: true)])
        await rig.player.resolving?.value
        if let id = rig.playing?.id { rig.player.handle(.started(id: id)) }
        await rig.yieldToTasks()
        #expect(!rig.music.calls.contains("stream v"))

        rig.music.release("version v")
        await rig.settle()
        #expect(rig.music.calls.contains("stream v"), "falls back to video once confirmed no song version exists")
        #expect(rig.music.calls.contains("segments v"))
    }
}
