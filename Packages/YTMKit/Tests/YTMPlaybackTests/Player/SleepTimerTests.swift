import Foundation
import Testing
@testable import YTMPlayback

@MainActor
struct SleepTimerTests {
    @Test func endOfSongStopsOnTheSongInsteadOfMovingOn() async {
        let rig = await started().play(songs("a", "b"))
        await rig.tick(at: 190)
        #expect(rig.audio.next != nil)

        rig.player.setSleepTimer(.endOfSong)
        #expect(rig.audio.next == nil, "the song queued after it is dropped")
        rig.player.onTick()
        await rig.settle()
        #expect(rig.audio.next == nil, "and nothing queued in its place")

        rig.player.handle(.finished)
        await rig.settle()
        #expect(rig.player.current?.id == "a")
        #expect(!rig.player.isPlaying)
        #expect(rig.audio.outputHold == .drain)
        #expect(rig.player.sleepTimer == nil)
    }

    @Test func onlyATimerInSongsEndsALoop() async {
        let rig = await started().play(songs("a", "b"))
        rig.player.setLoop(start: 10, end: 20)
        rig.player.setSleepTimer(.at(.now + 600))
        #expect(rig.player.loop == 10...20)
        rig.player.setSleepTimer(.songs(2))
        #expect(rig.player.loop == nil && rig.audio.loops.last == .some(nil), "a looped song never ends to be counted")
        #expect(rig.player.sleepTimer == .songs(2))
    }

    @Test func turnedOffNearTheEndTheNextSongStillQueues() async {
        let rig = await started().play(songs("a", "b"))
        rig.player.setSleepTimer(.endOfSong)
        await rig.tick(at: 190)
        #expect(rig.audio.next == nil)

        rig.player.setSleepTimer(nil)
        rig.player.onTick()
        await rig.settle()
        #expect(rig.audio.next?.id.hasPrefix("b#") == true)
    }

    @Test func songsCountDownThroughAnEndAndACrossingThenStopOnTheLast() async {
        let rig = await started().play(songs("a", "b", "c", "d"))
        rig.player.setSleepTimer(.songs(3))
        rig.player.handle(.finished)
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.current?.id == "b")
        #expect(rig.player.sleepTimer == .songs(2))

        await rig.tick(at: 190)
        let queued = rig.audio.next
        #expect(queued?.id.hasPrefix("c#") == true, "the next still queues before the last song")
        rig.player.handle(.advanced(id: queued?.id ?? ""))
        await rig.settle()
        #expect(rig.player.current?.id == "c")
        #expect(rig.player.sleepTimer == .endOfSong)

        rig.player.onTick()
        await rig.settle()
        #expect(rig.audio.next?.id.hasPrefix("d#") != true, "nothing queued after the last")
        rig.player.handle(.finished)
        await rig.settle()
        #expect(rig.player.current?.id == "c")
        #expect(!rig.player.isPlaying)
        #expect(rig.player.sleepTimer == nil)
    }

    @Test func aSkipCountsButLeavesTheLastSongToEnd() async {
        let rig = await started().play(songs("a", "b", "c"))
        rig.player.setSleepTimer(.songs(2))
        rig.player.next()
        await rig.settle()
        #expect(rig.player.current?.id == "b")
        #expect(rig.player.sleepTimer == .endOfSong)

        rig.player.next()
        await rig.settle()
        #expect(rig.player.current?.id == "c")
        #expect(rig.player.sleepTimer == .endOfSong, "the stop moves to the song skipped to")
    }

    @Test func nextOnTheLastSongWithAutoplayOffLeavesTheCount() async {
        let rig = await started().play(songs("a"))
        rig.settings.value.autoplay = false
        rig.player.apply(rig.settings.value)
        rig.player.setSleepTimer(.songs(3))
        rig.player.next()
        await rig.settle()
        #expect(rig.player.current?.id == "a")
        #expect(rig.player.sleepTimer == .songs(3))
    }

    /// With autoplay on, its radio comes back empty
    @Test(arguments: [false, true]) func theQueueRunningOutEndsTheCount(autoplay: Bool) async {
        let rig = await started().play(songs("a"))
        rig.settings.value.autoplay = autoplay
        rig.player.apply(rig.settings.value)
        rig.player.setSleepTimer(.songs(3))
        rig.player.handle(.finished)
        await rig.settle()
        #expect(!rig.player.isPlaying)
        #expect(rig.player.sleepTimer == nil)
    }

    @Test func aCountBelowOneStopsOnThisSong() async {
        let rig = await started().play(songs("a"))
        rig.player.setSleepTimer(.songs(0))
        #expect(rig.player.sleepTimer == .endOfSong)
    }

    @Test func timedPausesOnceItIsDue() async {
        let rig = await started().play(songs("a"))
        rig.player.setSleepTimer(.at(.now))
        await rig.player.sleepWait?.value
        #expect(!rig.player.isPlaying)
        #expect(rig.player.sleepTimer == nil)
    }

    @Test func wakingLateLeavesAPlaySinceAlone() async {
        let rig = await started().play(songs("a"))
        rig.player.setSleepTimer(.at(.now.addingTimeInterval(-60)))
        await rig.player.sleepWait?.value
        #expect(rig.player.isPlaying)
        #expect(rig.player.sleepTimer == nil)
    }

    @Test func turningOffCancelsTheWait() async {
        let rig = await started().play(songs("a"))
        rig.player.setSleepTimer(.at(.now))
        let wait = rig.player.sleepWait
        rig.player.setSleepTimer(nil)
        await wait?.value
        #expect(rig.player.isPlaying)
    }

    @Test func theFadeIsSquaredAndClamped() {
        #expect(PlayerController.sleepFade(left: 90) == 1)
        #expect(PlayerController.sleepFade(left: 30) == 1)
        #expect(PlayerController.sleepFade(left: 15) == 0.25)
        #expect(PlayerController.sleepFade(left: -1) == 0)
    }

    @Test func timedFadesThenPausesAtFullLevelAgain() async {
        let rig = await started().play(songs("a"))
        rig.player.setSleepTimer(.at(.now.addingTimeInterval(0.6)))
        await rig.yieldToTasks()
        #expect(rig.audio.fade < 1, "under half a minute left, so it fades at once")
        await rig.player.sleepWait?.value
        #expect(!rig.player.isPlaying)
        #expect(rig.audio.fade == 1)
    }

    @Test func turningOffMidFadeRestoresTheLevel() async {
        let rig = await started().play(songs("a"))
        rig.player.setSleepTimer(.at(.now.addingTimeInterval(20)))
        await rig.yieldToTasks()
        #expect(rig.audio.fade < 1)
        rig.player.setSleepTimer(nil)
        #expect(rig.audio.fade == 1)
        #expect(rig.player.isPlaying)
    }

    @Test func aSkipMidFadeTurnsTheTimerOff() async {
        let rig = await started().play(songs("a", "b"))
        rig.player.setSleepTimer(.at(.now.addingTimeInterval(20)))
        await rig.yieldToTasks()
        rig.player.next()
        #expect(rig.audio.fade == 1)
        #expect(rig.player.sleepTimer == nil)
    }

    @Test func aSystemResumeMidFadeLeavesTheTimer() async {
        let rig = await started().play(songs("a"))
        rig.player.setSleepTimer(.at(.now.addingTimeInterval(20)))
        await rig.yieldToTasks()
        rig.player.setPaused(true)
        rig.player.setPaused(false, user: false)
        #expect(rig.audio.fade < 1)
        #expect(rig.player.sleepTimer != nil)
        rig.player.setSleepTimer(nil)
    }

    @Test func resumingFromAQuietWaitStartsTheFadeAtTheRightLevel() async {
        let rig = await started().play(songs("a"))
        let player = rig.player
        player.setPaused(true)
        let deadline = Date.now.addingTimeInterval(15)
        player.setSleepTimer(.at(deadline))
        let pausedWait = player.sleepWait
        await rig.yieldToTasks()
        #expect(rig.audio.fade == 1)

        player.setPaused(false, user: false)
        await rig.yieldToTasks()
        #expect(pausedWait?.isCancelled == true)
        #expect(player.sleepTimer == .at(deadline))
        #expect(abs(rig.audio.fade - PlayerController.sleepFade(left: deadline.timeIntervalSinceNow)) < 0.02)
        let fading = player.sleepWait
        player.setPaused(true)
        #expect(fading?.isCancelled == true)
        player.setSleepTimer(nil)
        #expect(rig.audio.fade == 1)
    }

    @Test func aPausedTimerStillExpires() async {
        let rig = await started().play(songs("a"))
        rig.player.setPaused(true)
        rig.player.setSleepTimer(.at(.now.addingTimeInterval(0.1)))
        await rig.player.sleepWait?.value
        #expect(rig.player.sleepTimer == nil && rig.player.sleepWait == nil)
        #expect(!rig.player.isPlaying && rig.audio.fade == 1)
    }
}
