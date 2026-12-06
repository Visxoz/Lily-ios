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

    @Test func theNextTwoSongsAreReadWholeOnceThePlayingOneIsWhole() async {
        let rig = await playingWholly(songs("a", "b", "c", "d"), rig: started())
        await rig.player.prefetcher.readingAhead?.task.value
        #expect(read(rig) == ["b#", "c#"])
        #expect(rig.music.calls.filter { $0 == "stream b" }.count == 1, "the stream resolved ahead is read")
        rig.player.onTick()
        await rig.settle()
        #expect(rig.audio.readWhole.count == 2, "read once for the song playing")
    }

    @Test func nothingIsReadAheadBeforeFifteenSecondsHeardWhereverTheSongIs() async {
        let rig = await playingWholly(songs("a", "b"), heard: 14, from: 60, rig: started())
        #expect(rig.audio.readWhole.isEmpty)
        rig.audio.currentTime = 75
        rig.player.onTick()
        await rig.player.prefetcher.readingAhead?.task.value
        #expect(read(rig) == ["b#"])
    }

    @Test(arguments: [false, true])
    func nothingIsReadAheadOnAMeteredNetworkOrInLowDataMode(lowData: Bool) async {
        let rig = await started()
        rig.player.downloads.follow(online: true, metered: !lowData, constrained: lowData)
        _ = await playingWholly(songs("a", "b"), rig: rig)
        await rig.settle()
        #expect(rig.audio.readWhole.isEmpty)
    }

    /// Offline, metered, then Low Data Mode
    @Test(arguments: [(false, false), (true, false), (true, true)])
    func goingOfflineMeteredOrIntoLowDataModeStopsReadingAhead(online: Bool, lowData: Bool) async {
        let rig = await started()
        rig.music.set { $0.held = ["c"] }
        _ = await playingWholly(songs("a", "b", "c"), rig: rig)
        rig.player.downloads.follow(online: online, metered: online && !lowData, constrained: lowData)
        await rig.yieldToTasks()
        #expect(rig.player.prefetcher.readingAhead == nil)
        rig.music.release("c")
        await rig.settle()
        #expect(read(rig) == ["b#"])
    }

    @Test func savingPowerStopsReadingAheadAndWarmsNothingTillItEnds() async {
        let rig = await started()
        rig.music.set { $0.held = ["c"] }
        _ = await playingWholly(songs("a", "b", "c"), rig: rig)
        rig.player.downloads.setOnScreen(true)
        rig.player.savingPower = true
        #expect(rig.player.prefetcher.readingAhead == nil)
        #expect(rig.player.animatedArt == .off)
        let warmed = rig.audio.warmed.count
        rig.music.release("c")
        rig.player.warmGuess(song("x"))
        rig.player.prefetchNext()
        rig.audio.currentTime = 16
        rig.player.onTick()
        await rig.settle()
        #expect(read(rig) == ["b#"])
        #expect(rig.audio.guessed.isEmpty)
        #expect(rig.audio.warmed.count == warmed)
        rig.player.savingPower = false
        #expect(rig.player.animatedArt == rig.settings.value.animatedArt)
        rig.player.warmGuess(song("x"))
        rig.player.prefetchNext()
        rig.audio.currentTime = 17
        rig.player.onTick()
        await rig.settle()
        await rig.player.prefetcher.readingAhead?.task.value
        #expect(read(rig).last == "c#")
        #expect(rig.audio.guessed.map { $0.id.prefix(2) } == ["x#"])
        #expect(rig.audio.warmed.count > warmed)
    }

    @Test func aQueueEditRestartsTheReadOnTheNextTickWithWhatIsNextNow() async {
        let rig = await started()
        rig.music.set { $0.held = ["c"] }
        _ = await playingWholly(songs("a", "b", "c", "d"), rig: rig)
        rig.player.removeFromQueue(atOffsets: [2])
        rig.audio.currentTime = 16
        rig.player.onTick()
        rig.music.release("c")
        await rig.settle()
        await rig.player.prefetcher.readingAhead?.task.value
        let wholes = read(rig)
        #expect(!wholes.contains("c#"))
        #expect(wholes.last == "d#")
    }

    @Test func anEditFurtherDownTheQueueLeavesTheReadGoing() async {
        let rig = await started()
        rig.music.set { $0.held = ["c"] }
        _ = await playingWholly(songs("a", "b", "c", "d", "e"), rig: rig)
        let reading = rig.player.prefetcher.readingAhead?.task
        rig.player.removeFromQueue(atOffsets: [4])
        rig.player.addToQueue([song("f")])
        rig.audio.currentTime = 16
        rig.player.onTick()
        #expect(reading != nil && rig.player.prefetcher.readingAhead?.task == reading)
        rig.music.release("c")
        await rig.settle()
        await reading?.value
        #expect(read(rig) == ["b#", "c#"])
    }

    @Test func theSleepTimerReadsOnlyTheSongsThatWillPlay() async {
        let rig = await playingWholly(songs("a", "b", "c"), heard: 14, rig: started())
        rig.player.setSleepTimer(.endOfSong)
        rig.audio.currentTime = 15
        rig.player.onTick()
        #expect(rig.player.prefetcher.readingAhead != nil, "the read ran, finding nothing to read")
        await rig.player.prefetcher.readingAhead?.task.value
        #expect(rig.audio.readWhole.isEmpty)
        rig.player.setSleepTimer(.songs(2))
        rig.audio.currentTime = 16
        rig.player.onTick()
        await rig.player.prefetcher.readingAhead?.task.value
        #expect(read(rig) == ["b#"])
    }

    @Test func aSongOverThirtyMegabytesIsLeftToStream() async {
        let rig = await started()
        rig.music.set { $0.lengths = ["c": 40_000_000] }
        _ = await playingWholly(songs("a", "b", "c", "d"), rig: rig)
        await rig.player.prefetcher.readingAhead?.task.value
        #expect(read(rig) == ["b#"])
    }

    @Test func aReadThatDoesNotFinishStopsTheRest() async {
        let rig = await started()
        rig.audio.wholeReads = false
        _ = await playingWholly(songs("a", "b", "c"), rig: rig)
        await rig.player.prefetcher.readingAhead?.task.value
        #expect(read(rig) == ["b#"])
    }

    @Test func readingAheadStopsWhereTheCacheCouldNotHoldItBesideThePlayingSong() async {
        let rig = await started()
        rig.settings.value.audioCacheBytes = 2500
        rig.player.apply(rig.settings.value)
        _ = await playingWholly(songs("a", "b", "c"), rig: rig)
        await rig.player.prefetcher.readingAhead?.task.value
        #expect(read(rig) == ["b#"], "a, b and c come to 3000 bytes")
    }

    @Test func aSkipStopsReadingAheadKeepingTheStreamItHad() async {
        let rig = await started()
        rig.music.set { $0.held = ["c"] }
        _ = await playingWholly(songs("a", "b", "c"), rig: rig)
        rig.player.next()
        rig.music.release("c")
        await rig.settle()
        #expect(read(rig) == ["b#"])
        #expect(rig.player.prefetcher.has("c"))
    }

    /// The first two characters of each song read whole
    private func read(_ rig: Rig) -> [Substring] {
        rig.audio.readWhole.map { $0.id.prefix(2) }
    }

    /// Plays `tracks` wholly cached, ticking `heard` seconds from `start`
    private func playingWholly(_ tracks: [Track], heard: Int = 15, from start: Int = 0, rig: Rig) async -> Rig {
        await rig.play(tracks)
        rig.audio.bufferedFraction = 1
        rig.tick(through: start...start + heard)
        await rig.yieldToTasks()
        return rig
    }
}
