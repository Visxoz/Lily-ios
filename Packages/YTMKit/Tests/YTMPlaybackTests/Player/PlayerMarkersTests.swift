import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct PlayerMarkersTests {
    @Test func asksOncePerSongShownAndKeepsTheAnswer() async {
        let rig = await started()
        let found = Markers(replays: ReplayCurve(intensities: [0.2, 1], peak: 30), chapters: [Chapter(title: "Intro", start: 0), Chapter(title: "Talk", start: 49)])
        rig.music.set { $0.markers["a"] = found }
        rig.player.play(songs("a", "b"))
        await rig.settle()
        let asked = { rig.music.calls.filter { $0.hasPrefix("markers") } }
        #expect(asked().isEmpty, "not asked for until shown")

        rig.player.loadMarkers()
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        #expect(rig.player.markers == found)

        rig.player.next()
        await rig.settle()
        #expect(rig.player.markers == nil, "dropped with its song")
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        #expect(rig.player.markers == Markers(replays: nil, chapters: []), "b has none, told from not yet")

        rig.player.play(songs("a"))
        await rig.settle()
        rig.player.loadMarkers()
        #expect(rig.player.markers == found, "kept from before")
        #expect(asked() == ["markers a", "markers b"])
    }

    @Test func aFailureShowsUntilAskedAgain() async {
        let rig = await started()
        rig.music.set { $0.failing = ["markers a"] }
        rig.player.play(songs("a", "b"))
        await rig.settle()
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        #expect(rig.player.markers == nil)
        #expect(rig.player.markersError != nil)

        rig.music.set { $0.failing = [] }
        rig.player.loadMarkers()
        #expect(rig.player.markersError == nil, "cleared as it's asked again")
        await rig.player.markersLoad?.value
        #expect(rig.player.markers == Markers(replays: nil, chapters: []))

        rig.music.set { $0.failing = ["markers b"] }
        rig.player.next()
        await rig.settle()
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        #expect(rig.player.markersError != nil)
        rig.player.play(songs("a"))
        await rig.settle()
        #expect(rig.player.markersError == nil, "dropped with its song")
    }

    @Test func keepingAKeyAlreadyHeldEmptiesNothing() {
        var cache = ["a": 1, "b": 2]
        cache.keep(3, for: "a", limit: 2)
        #expect(cache == ["a": 3, "b": 2])
        cache.keep(4, for: "c", limit: 2)
        #expect(cache == ["c": 4], "full, so a new one starts over")
    }
}
