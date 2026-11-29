import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct ZeroVolumeTests {
    @Test func onlyTurningTheVolumeToZeroOnTheSameOutputCounts() {
        let speaker = ["Speaker"]
        let playing = VolumeReading(level: 0.5, route: speaker)
        #expect(playing.turnedDown(to: VolumeReading(level: 0, route: speaker)))
        #expect(!playing.turnedDown(to: VolumeReading(level: 0.25, route: speaker)), "down, not off")
        #expect(!VolumeReading(level: 0, route: speaker).turnedDown(to: VolumeReading(level: 0, route: speaker)), "already off")
        #expect(!playing.turnedDown(to: VolumeReading(level: 0, route: ["Headphones"])), "a new output's own volume")
    }

    @Test func turningTheVolumeDownPausesWithTheSettingOn() async {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        rig.settings.value.pauseAtZeroVolume = true
        rig.player.play(songs("a", "b"))
        await rig.settle()
        await rig.soundStarts()
        rig.player.volumeTurnedDown()
        #expect(!rig.player.isPlaying)
        #expect(rig.audio.log.last == "pause")
        #expect(rig.player.current?.id == "a", "the queue and the song stay")
        #expect(await toasts.next() == "Paused, as the volume was turned all the way down")
    }

    @Test func turningTheVolumeDownPlaysOnWithTheSettingOff() async {
        let rig = await started()
        rig.player.play(songs("a"))
        await rig.settle()
        await rig.soundStarts()
        rig.player.volumeTurnedDown()
        #expect(rig.player.isPlaying)
        #expect(!rig.audio.log.contains("pause"))
    }
}
