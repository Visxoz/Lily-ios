import Foundation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct FadeOnSkipTests {
    @Test func aSkipWhilePlayingBlendsIntoAStreamAtHand() async {
        let rig = await started()
        rig.settings.value.fadeOnSkip = true
        rig.player.play(songs("a", "b", "c"))
        await rig.settle()
        #expect(rig.audio.blended.isEmpty, "nothing sounding yet to blend out of")
        await rig.soundStarts()
        let stops = rig.audio.log.filter { $0 == "stop" }.count
        rig.player.next()
        let id = rig.playing?.id
        #expect(id?.hasPrefix("b#") == true)
        #expect(rig.audio.blended.count == 1 && rig.audio.blended.first == id, "resolved ahead, so it blends")
        #expect(rig.audio.log.filter { $0 == "stop" }.count == stops, "the song before left sounding")
    }

    @Test func aSkipCutsWithFadeOnSkipOff() async {
        let rig = await started().play(songs("a", "b", "c"))
        let stops = rig.audio.log.filter { $0 == "stop" }.count
        rig.player.next()
        #expect(rig.playing?.id.hasPrefix("b#") == true)
        #expect(rig.audio.blended.isEmpty)
        #expect(rig.audio.log.filter { $0 == "stop" }.count == stops + 1, "the song before stopped as ever")
    }

    @Test func aFailureMovesOnWithoutABlend() async {
        let rig = await started()
        rig.settings.value.fadeOnSkip = true
        await rig.play(songs("a", "b"))
        rig.player.handle(.failed(id: rig.playing?.id ?? "", message: "No audio."))
        await rig.settle()
        #expect(rig.playing?.id.hasPrefix("b#") == true)
        #expect(rig.audio.blended.isEmpty)
    }
}
