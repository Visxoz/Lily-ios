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
        await rig.play(songs("a"))
        #expect(rig.history.history.tracks.isEmpty)
        #expect(!rig.music.calls.contains("report a"), "nor in YouTube's")
        #expect(await rig.scrobblers[0].nowPlaying == ["a"])

        rig.settings.value.historyPaused = false
        await rig.play(songs("b"))
        #expect(rig.history.history.tracks.map(\.id) == ["b"])
        #expect(rig.music.calls.contains("report b"))
    }

    @Test func aPlayCountsAfterTheDelayChosen() async {
        let rig = await started()
        rig.settings.value.playCountsAfter = 10
        await rig.play(songs("a"))
        rig.tick(through: 0...9)
        #expect(rig.history.history.heard.isEmpty, "9 s heard")
        rig.audio.currentTime = 10
        rig.player.onTick()
        #expect(rig.history.history.heard.map(\.id) == ["a"])
    }
}
