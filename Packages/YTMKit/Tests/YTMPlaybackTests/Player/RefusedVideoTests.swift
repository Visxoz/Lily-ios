import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct RefusedVideoTests {
    private func versionCalls(_ rig: Rig) -> [String] {
        rig.music.calls.filter { $0.hasPrefix("version") }
    }

    @Test func aRefusedMusicVideoPlaysItsSongInstead() async {
        let rig = await started()
        rig.music.set {
            $0.refused = ["v"]
            $0.songVersions["v"] = song("s")
        }
        rig.player.play([song("v", video: true), song("b")])
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["s", "b"])
        #expect(rig.playing?.cacheKey == "s-251")
        #expect(!rig.player.isPickedVersion("s"), "not kept as a pick")
    }

    @Test func aRefusedSongOrAVideoWithNoSongMovesOnAsBefore() async {
        let rig = await started()
        rig.music.set { $0.refused = ["a", "v"] }
        rig.player.play([song("a"), song("v", video: true), song("b")])
        await rig.settle()
        #expect(rig.player.current?.id == "b")
        #expect(versionCalls(rig) == ["version v"], "asked of the video alone")

        rig.player.play([song("v", video: true), song("c")])
        await rig.settle()
        #expect(rig.player.current?.id == "c")
        #expect(versionCalls(rig) == ["version v"], "looked up once")
    }

    @Test func aSongVersionThatIsAVideoOrRefusedTooMovesOn() async {
        let rig = await started()
        rig.music.set {
            $0.refused = ["v", "w", "x", "s"]
            $0.songVersions = ["v": song("w", video: true), "w": song("v", video: true), "x": song("s")]
        }
        rig.player.play([song("v", video: true), song("b")])
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["v", "b"] && rig.player.current?.id == "b", "never a video for a video")

        rig.player.play([song("x", video: true), song("c")])
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["s", "c"] && rig.player.current?.id == "c")
    }

    @Test func aFailedLookupMovesOnAsBefore() async {
        let rig = await started()
        rig.music.set {
            $0.refused = ["v"]
            $0.songVersions["v"] = song("s")
            $0.failing = ["version v"]
        }
        rig.player.play([song("v", video: true), song("b")])
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["v", "b"] && rig.player.current?.id == "b")
    }

    @Test func aLookupOutrunByAnotherSongChangesNothing() async {
        let rig = await started()
        rig.music.set {
            $0.refused = ["v"]
            $0.songVersions["v"] = song("s")
            $0.held = ["version v"]
        }
        rig.player.play([song("v", video: true)])
        await rig.yieldToTasks()
        rig.player.play(songs("b"))
        rig.music.release("version v")
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["b"])
        #expect(rig.playing?.cacheKey == "b-251" && rig.player.isPlaying, "the old song's failure never reached b")
        #expect(!rig.music.calls.contains("stream s"))
    }
}
