import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct HeadphoneCorrectionTests {
    @Test func theCorrectionFollowsTheOutput() async {
        let rig = await started()
        let correction: [Float] = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]
        rig.settings.value.saveHeadphoneProfile(HeadphoneProfile(device: "buds", name: "Buds", gains: correction))
        rig.player.apply(rig.settings.value)
        #expect(!rig.audio.equaliser.enabled, "not playing through them yet")
        rig.player.outputChanged(to: OutputDevice(uid: "buds", name: "Buds", isHeadphones: true, isWired: false))
        #expect(rig.audio.equaliser.enabled && rig.audio.equaliser.gains == correction)
        rig.player.outputChanged(to: OutputDevice(uid: "speaker", name: "Speaker", isHeadphones: false, isWired: false))
        #expect(!rig.audio.equaliser.enabled)
    }

    @Test func aNewOutputCostsNothingWithNoCorrectionSaved() async {
        let rig = await started()
        rig.audio.equaliser = (true, [5])
        rig.player.outputChanged(to: OutputDevice(uid: "buds", name: "Buds", isHeadphones: true, isWired: false))
        #expect(rig.audio.equaliser.gains == [5], "never sent")
        #expect(rig.player.output?.uid == "buds")
    }
}
