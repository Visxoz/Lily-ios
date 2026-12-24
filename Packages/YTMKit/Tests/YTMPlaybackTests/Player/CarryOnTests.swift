import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct CarryOnTests {
    @Test func tellsTheNetworkComingBack() {
        #expect(PlayerController.isBack(false, after: nil), "online again")
        #expect(PlayerController.isBack(true, after: false), "from Wi-Fi to mobile data")
        #expect(!PlayerController.isBack(false, after: false), "still the network it stopped on")
        #expect(!PlayerController.isBack(nil, after: false), "offline")
    }

    @Test func carriesOnWhereItStoppedAsOnePlay() async throws {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        try await dropForGood(rig)
        #expect(await toasts.next() == "Lost the connection. Press play to carry on.")
        #expect(rig.player.reopenWait?.isCancelled == false, "waiting for the network")
        #expect(rig.player.stoppedOnDrop(of: "a", generation: rig.player.playback.generation))

        rig.player.carryOn()
        await rig.settle()
        #expect(await toasts.next() == "Back online; carrying on")
        #expect(rig.audio.played.last?.from == 42 && rig.player.isPlaying)
        #expect(rig.player.playback.reopen?.tries == 0, "a drop now gets every try again")
        await rig.soundStarts()
        #expect(await rig.scrobblers[0].nowPlaying == ["a"], "one play")
    }

    @Test func carriesOnOncePerDropUntilTheSongSounds() async throws {
        let rig = await started()
        try await dropForGood(rig)
        rig.player.carryOn()
        await rig.settle()
        #expect(rig.player.playback.carriedOn == "a")
        await rig.soundStarts()
        #expect(rig.player.playback.carriedOn == nil, "it played, so a later drop is a new one")

        try dropAgain(rig)
        #expect(rig.player.reopenWait?.isCancelled == false, "waiting for the network again, with no Play between")

        rig.player.carryOn()
        await rig.settle()
        // Still gone, the tries run out again before it sounds
        try dropAgain(rig)
        #expect(!rig.player.isPlaying && rig.player.reopenWait?.isCancelled == true, "left to Play")
    }

    @Test func leavesItToPlayOnceUnpluggedWhileReopening() async throws {
        let rig = await started().play(songs("a", "b"))
        rig.player.downloads.setOnScreen(true)
        rig.player.handle(.dropped(id: try #require(rig.playing).id))
        rig.player.forgetCarryOn()
        rig.player.playback.reopen = ("a", PlayerController.maxReopens)
        rig.player.startCurrent()
        await rig.settle()
        rig.player.handle(.dropped(id: try #require(rig.playing).id))
        #expect(!rig.player.isPlaying && rig.player.reopenWait?.isCancelled != false, "never waits for the network")
    }

    @Test func leavesItToPlayOncePausedOrMovedOn() async throws {
        let rig = await started()
        try await dropForGood(rig)
        let generation = rig.player.playback.generation
        rig.player.setPaused(true)
        #expect(rig.player.reopenWait?.isCancelled == true)

        rig.player.jump(to: 1)
        await rig.settle()
        #expect(!rig.player.stoppedOnDrop(of: "a", generation: generation))
    }

    @Test func waitsForNoNetworkWhenTheOutputGaveUp() async throws {
        let rig = await started().play(songs("a"))
        rig.player.downloads.setOnScreen(true)
        rig.player.playback.reopen = ("a", PlayerController.maxOutputReopens)
        rig.player.handle(.outputFailed(id: try #require(rig.playing).id))
        #expect(rig.player.reopenWait == nil)
    }

    @Test func networkChangesCarryOnWithoutWaitingForAPoll() async throws {
        let rig = await started()
        try await dropForGood(rig)
        let downloads = rig.player.downloads
        downloads.follow(online: true, metered: false, constrained: true)
        await rig.settle()
        #expect(!rig.player.isPlaying)
        downloads.follow(online: false, metered: false)
        await rig.settle()
        #expect(!rig.player.isPlaying)
        downloads.follow(online: true, metered: false)
        await rig.settle()
        #expect(rig.player.isPlaying && rig.audio.played.last?.from == 42)
    }

    @Test func catchesAMoveToMobileDataBeforeTheWaiterStarts() async throws {
        let rig = await started()
        try await dropForGood(rig)
        rig.player.downloads.follow(online: true, metered: true)
        await rig.settle()
        #expect(rig.player.isPlaying && rig.audio.played.last?.from == 42)
    }

    @Test func backgroundingRetiresTheWaitEvenIfTheNetworkReturnsLater() async throws {
        let rig = await started()
        try await dropForGood(rig)
        let downloads = rig.player.downloads
        downloads.setOnScreen(false)
        downloads.setOnScreen(true)
        downloads.follow(online: true, metered: true)
        await rig.settle()
        #expect(!rig.player.isPlaying)
        #expect(rig.player.reopenWait?.isCancelled == true)
    }

    /// Plays a, then drops its connection one time too many, 42 s in
    private func dropForGood(_ rig: Rig) async throws {
        rig.player.downloads.setOnScreen(true)
        await rig.play(songs("a", "b"))
        rig.audio.currentTime = 42
        try dropAgain(rig)
    }

    /// Drops a's connection one time too many
    private func dropAgain(_ rig: Rig) throws {
        rig.player.playback.reopen = ("a", PlayerController.maxReopens)
        rig.player.handle(.dropped(id: try #require(rig.playing).id))
    }
}
