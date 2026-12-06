import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct VersionPickTests {
    @Test func aPickPlaysInTheSongsPlaceWhenNextAndIsKept() async throws {
        let rig = await started()
        await rig.play(songs("a", "b"))
        rig.player.pickVersion(song("live"), for: song("b"))
        #expect(rig.player.queue.items.map(\.id) == ["a", "live"])
        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.current?.id == "live")
        let saved = try #require(rig.store.load(VersionPicks.self, from: .versions))
        #expect(saved.version(of: "b")?.id == "live")
        #expect(rig.player.versionPick(for: song("live")).original.id == "b", "opened on the pick, the sheet is the original's")
    }

    @Test func thePlayingSongSwitchesAtOnceAndTheOriginalTakesThePickBack() async {
        let rig = await started()
        await rig.play(songs("a"))
        rig.player.pickVersion(song("live"), for: song("a"))
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.current?.id == "live")

        await rig.play(songs("x", "a"), startAt: 1)
        #expect(rig.player.current?.id == "live", "started as its pick")
        rig.player.pickVersion(song("a"), for: song("a"))
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.current?.id == "a")
        #expect(rig.player.versionPick(for: song("a")).version.id == "a")
    }

    @Test func aPickedVideoIsNeverSwappedBackForItsSongVersion() async {
        let rig = await started()
        rig.music.set { $0.songVersions["v"] = song("s") }
        await rig.play(songs("a", "s"))
        rig.player.pickVersion(song("v", video: true), for: song("s"))
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["a", "v"])
        rig.player.next()
        await rig.settle()
        #expect(rig.player.current?.id == "v")
    }

    @Test func picksKeepTheNewestPastTheLimitAndNeverChain() {
        var picks = VersionPicks()
        for index in 0...VersionPicks.limit {
            picks.pick(song("p\(index)"), for: song("o\(index)"), now: Date(timeIntervalSince1970: Double(index)))
        }
        #expect(picks.version(of: "o0") == nil, "the oldest goes")
        #expect(picks.version(of: "o\(VersionPicks.limit)")?.id == "p\(VersionPicks.limit)")
        picks.pick(song("o1"), for: song("o1"))
        #expect(picks.version(of: "o1") == nil, "the original takes it back")
        #expect(picks.original(of: "p2")?.id == "o2")
        picks.pick(song("o3"), for: song("d"))
        #expect(picks.version(of: "o3") == nil, "a version loses its own pick")
        picks.pick(song("shared"), for: song("x"), now: Date(timeIntervalSince1970: 10_000))
        picks.pick(song("shared"), for: song("y"), now: Date(timeIntervalSince1970: 10_001))
        #expect(picks.original(of: "shared")?.id == "y", "the newest of two sharing a version")
    }

    @Test func aPickThatWontReadLosesOnlyItself() throws {
        var picks = VersionPicks()
        picks.pick(song("p"), for: song("o"))
        var file = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(picks)) as? [String: Any])
        file["bad"] = ["original": 1]
        let read = try JSONDecoder().decode(VersionPicks.self, from: JSONSerialization.data(withJSONObject: file))
        #expect(read.version(of: "o")?.id == "p")
        #expect(read.version(of: "bad") == nil)
    }
}
