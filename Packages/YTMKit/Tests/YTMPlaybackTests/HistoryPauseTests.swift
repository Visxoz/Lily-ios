import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct HistoryPauseTests {
    @Test func aPausedHistoryKeepsNothingButStillScrobbles() async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        await rig.player.start()
        rig.settings.value.historyPaused = true
        rig.player.play(songs("a"))
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.history.history.tracks.isEmpty)
        #expect(!rig.music.calls.contains("report a"), "nor in YouTube's")
        #expect(await rig.scrobblers[0].nowPlaying == ["a"])

        rig.settings.value.historyPaused = false
        rig.player.play(songs("b"))
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.history.history.tracks.map(\.id) == ["b"])
        #expect(rig.music.calls.contains("report b"))
    }

    @Test func aPlayCountsAfterTheDelayChosen() async {
        let rig = await started()
        rig.settings.value.playCountsAfter = 10
        rig.player.play(songs("a"))
        await rig.settle()
        await rig.soundStarts()
        for second in 0...9 {
            rig.audio.currentTime = Double(second)
            rig.player.onTick()
        }
        #expect(rig.history.history.heard.isEmpty, "9 s heard")
        rig.audio.currentTime = 10
        rig.player.onTick()
        #expect(rig.history.history.heard.map(\.id) == ["a"])
    }
}
