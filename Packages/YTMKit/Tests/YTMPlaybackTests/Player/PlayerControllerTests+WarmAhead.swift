import Foundation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

extension PlayerControllerTests {
    @Test func aSongShownIsWarmedSoItsTapAsksNothingAgain() async {
        let rig = await started()
        rig.player.downloads.setOnScreen(true)
        rig.player.warmGuess(song("x"))
        await rig.settle()
        #expect(rig.audio.guessed.map { $0.id.prefix(2) } == ["x#"])
        #expect(rig.audio.warmed.isEmpty, "the queue's own warm-up is left alone")
        rig.player.play([song("x")])
        await rig.settle()
        #expect(rig.playing?.id.hasPrefix("x#") == true)
        #expect(rig.music.calls.filter { $0 == "stream x" }.count == 1)
    }

    @Test func aGuessStillResolvingIsTakenForMonochromeToBetterOnlyWithLossless() async throws {
        let rig = await started()
        rig.player.downloads.setOnScreen(true)
        rig.player.warmGuess(song("x"))
        let untaken = rig.player.pendingGuess("x") == nil
        #expect(untaken)
        #expect(rig.player.prefetcher.isPending("x"), "left to be joined as it is")
        // Off again before anything awaits, so the player never applies it and Monochrome, shared by every test, stays off
        rig.settings.value.lossless = true
        let taken = rig.player.pendingGuess("x")
        rig.settings.value.lossless = false
        #expect(!rig.player.prefetcher.isPending("x"))
        let stream = try await taken?()
        #expect(stream?.itag == FakeMusic.stream("x").itag)
        #expect(rig.music.calls.filter { $0 == "stream x" }.count == 1)
    }

    @Test func aGuessShownAgainIsWarmedAgainFromItsKeptStream() async {
        let rig = await started()
        rig.player.downloads.setOnScreen(true)
        for id in ["x", "y", "x"] {
            rig.player.warmGuess(song(id))
            await rig.settle()
        }
        #expect(rig.audio.guessed.map { $0.id.prefix(2) } == ["x#", "y#", "x#"])
        #expect(rig.music.calls.filter { $0 == "stream x" }.count == 1)
    }

    @Test func aSongShownIsNotWarmedOffScreenOrOnAMeteredNetwork() async {
        let rig = await started()
        rig.player.warmGuess(song("x"))
        rig.player.downloads.setOnScreen(true)
        rig.player.downloads.follow(online: true, metered: true)
        rig.player.warmGuess(song("y"))
        await rig.settle()
        #expect(!rig.music.calls.contains { $0.hasPrefix("stream") })
        #expect(rig.audio.guessed.isEmpty)
    }

    @Test func aSongShownIsNotWarmedInLowDataMode() async {
        let rig = await started()
        rig.player.downloads.setOnScreen(true)
        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        rig.player.warmGuess(song("x"))
        await rig.settle()
        #expect(!rig.music.calls.contains { $0.hasPrefix("stream") })
        #expect(rig.audio.guessed.isEmpty)
    }

    @Test func leavingThePageDropsItsGuessStillResolving() async {
        let rig = await started()
        rig.player.downloads.setOnScreen(true)
        rig.music.set { $0.held = ["x"] }
        rig.player.warmGuess(song("x"))
        await rig.yieldToTasks()
        rig.player.dropGuess("x")
        rig.music.release("x")
        await rig.settle()
        #expect(!rig.player.prefetcher.has("x"))
        #expect(rig.audio.guessed.isEmpty)
    }

    @Test func leavingThePageDuringGuessDelayCancelsBeforeAnyNetworkCall() async throws {
        let rig = await started()
        rig.player.downloads.setOnScreen(true)
        rig.player.guessDelay = .seconds(30)
        rig.player.warmGuess(song("x"))
        #expect(rig.player.guessing != nil)
        rig.player.dropGuess("x")
        await rig.settle()
        #expect(rig.player.guessing == nil)
        #expect(!rig.music.calls.contains("stream x"))
        #expect(rig.audio.guessed.isEmpty)
    }

    @Test func aNewerGuessDropsAnOlderOneStillResolving() async {
        let rig = await started()
        rig.player.downloads.setOnScreen(true)
        rig.music.set { $0.held = ["x"] }
        rig.player.warmGuess(song("x"))
        await rig.yieldToTasks()
        rig.player.warmGuess(song("y"))
        rig.music.release("x")
        await rig.settle()
        #expect(!rig.player.prefetcher.has("x"))
        #expect(rig.player.prefetcher.has("y"))
        #expect(rig.audio.guessed.map { $0.id.prefix(2) } == ["y#"])
    }

    @Test func guessesNeverCountTowardThePremiumCounters() async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        _ = await started(rig)
        rig.player.downloads.setOnScreen(true)
        for id in ["x", "y", "z", "w"] {
            rig.player.warmGuess(song(id))
            await rig.settle()
        }
        #expect(rig.music.calls.contains("premium w"))
        #expect(rig.player.chooser.status == .unknown, "songs without Premium formats, yet only guessed")
    }

    @Test func ticksNeverTriggerFullSongBackgroundReadsBeyondNextWarm() async {
        let rig = await started()
        await rig.play(songs("a", "b", "c", "d"))
        rig.audio.bufferedFraction = 1
        rig.tick(through: 0...30)
        await rig.settle()
        // Only the immediate next track is resolved and warmed, never tracks c or d
        #expect(rig.music.calls.filter { $0.hasPrefix("stream ") } == ["stream a", "stream b"])
        #expect(rig.audio.warmed.map { $0.id.prefix(2) } == ["b#"])
    }

    @Test func savingPowerAndReduceMotionGateAnimatedArtAndPrefetch() async {
        let rig = await started()
        await rig.play(songs("a", "b", "c"))
        rig.player.downloads.setOnScreen(true)
        rig.player.savingPower = true
        #expect(rig.player.animatedArt == .off)
        let warmed = rig.audio.warmed.count
        rig.player.warmGuess(song("x"))
        rig.player.prefetchNext()
        await rig.settle()
        #expect(rig.audio.guessed.isEmpty)
        #expect(rig.audio.warmed.count == warmed)

        rig.player.savingPower = false
        rig.player.reduceMotion = true
        #expect(rig.player.animatedArt == .off, "Reduce Motion disables animated art")
        rig.player.reduceMotion = false
        #expect(rig.player.animatedArt == rig.settings.value.animatedArt)
        rig.player.warmGuess(song("x"))
        rig.player.prefetchNext()
        await rig.settle()
        #expect(rig.audio.guessed.map { $0.id.prefix(2) } == ["x#"])
        #expect(rig.audio.warmed.count > warmed)
    }

    @Test func leavingLowPowerOrLowDataModeArmsTheNextTrackPrefetch() async {
        let power = await started()
        power.player.savingPower = true
        await power.play(songs("a", "b"))
        #expect(!power.music.calls.contains("stream b"), "barred while saving power")
        power.player.savingPower = false
        await power.settle()
        #expect(power.music.calls.contains("stream b"))

        let data = await started()
        data.player.downloads.follow(online: true, metered: false, constrained: true)
        await data.yieldToTasks()
        await data.play(songs("a", "b"))
        #expect(!data.music.calls.contains("stream b"), "barred in Low Data Mode")
        data.player.downloads.follow(online: true, metered: false, constrained: false)
        await data.settle()
        #expect(data.music.calls.contains("stream b"))
    }
}
