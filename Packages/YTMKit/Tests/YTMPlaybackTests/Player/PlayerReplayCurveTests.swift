import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct PlayerReplayCurveTests {
    @Test func asksOncePerSongShownAndKeepsTheAnswer() async {
        let rig = await started()
        let curve = ReplayCurve(intensities: [0.2, 1], peak: 30)
        rig.music.set { $0.replayCurves["a"] = curve }
        rig.player.play(songs("a", "b"))
        await rig.settle()
        let asked = { rig.music.calls.filter { $0.hasPrefix("replays") } }
        #expect(asked().isEmpty, "not asked for until shown")

        rig.player.loadReplayCurve()
        rig.player.loadReplayCurve()
        await rig.player.replayCurveLoad?.value
        #expect(rig.player.replayCurve == curve)

        rig.player.next()
        await rig.settle()
        #expect(rig.player.replayCurve == nil, "dropped with its song")
        rig.player.loadReplayCurve()
        await rig.player.replayCurveLoad?.value
        #expect(rig.player.replayCurve == nil, "b has none")

        rig.player.play(songs("a"))
        await rig.settle()
        rig.player.loadReplayCurve()
        #expect(rig.player.replayCurve == curve, "kept from before")
        #expect(asked() == ["replays a", "replays b"])
    }
}
