import Foundation
import Testing
@testable import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct StreamRecoveryTests {
    @Test func aDroppedSongReopensWhereItFirstStopped() {
        var playback = PlaybackState()
        playback.started = true
        #expect(playback.reopenTry("a", position: 42) == 1)
        #expect(playback.playRecorded == playback.generation)
        playback.started = false
        playback.generation += 1
        #expect(playback.reopenTry("a", position: 0) == 2, "the reopen failed too")
        #expect(playback.resume?.id == "a" && playback.resume?.position == 42, "not where the stopped player is")
        #expect(playback.reopening("a"))

        #expect(playback.reopenTry("b", position: 9) == 1, "another song starts over")
        #expect(!playback.reopening("a"))
        #expect(playback.resume?.id == "a" && playback.resume?.position == 42, "b never sounded, so has no place to carry on from")
    }

    @Test func opensADroppedSongAgainWithoutASecondPlay() async throws {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        await rig.play(songs("a", "b"))
        rig.audio.currentTime = 42
        rig.player.handle(.dropped(id: try #require(rig.playing).id))
        #expect(await toasts.next() == "Lost the connection; trying again")
        #expect(rig.player.current?.id == "a", "not skipped")
        #expect(rig.player.isPlaying && rig.player.isBuffering)
        #expect(rig.player.currentTime == 42)

        rig.player.seek(to: 50)
        rig.player.startCurrent()
        await rig.settle()
        #expect(rig.audio.played.last?.from == 50, "where it was sought to while waiting")
        await rig.soundStarts()
        #expect(await rig.scrobblers[0].nowPlaying == ["a"], "one play")
        #expect(rig.player.playback.reopen == nil && rig.player.playback.resume == nil)
    }

    @Test func keepsTryingWhileTheReopenCantResolve() async throws {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        await rig.play(songs("a", "b"))
        rig.audio.currentTime = 42
        rig.player.handle(.dropped(id: try #require(rig.playing).id))
        #expect(await toasts.next() == "Lost the connection; trying again")

        rig.music.set { $0.failing = ["a"] }
        rig.player.startCurrent()
        await rig.settle()
        #expect(rig.player.current?.id == "a", "still offline, so not skipped as a song that can't play")
        #expect(rig.player.playback.reopen?.tries == 2)
        #expect(rig.player.isPlaying && rig.player.isBuffering && rig.player.currentTime == 42)
    }

    @Test func aSeekOnceTheEngineHasTheSongIsNotKeptForItsRetry() async throws {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.premium["a"] = true
        }
        await rig.player.start()
        rig.player.play(songs("a", "b"))
        await rig.settle()
        rig.player.seek(to: 50)
        #expect(rig.audio.seeks == [50] && rig.player.playback.resume == nil, "the engine has the song, so takes the seek")
        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged))
        await rig.settle()
        #expect(rig.player.stream?.isPremium == false)
        #expect(rig.audio.played.last?.from == 0, "as on Windows")
    }

    @Test func aKeptCopyThatFailsIsDroppedAndStreamedOnce() async throws {
        let rig = await started().play(songs("a", "b"))
        rig.audio.currentTime = 60
        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged, fromCopy: true))
        await rig.settle()
        #expect(rig.audio.removedCopies == ["a-251"])
        #expect(rig.player.current?.id == "a" && rig.player.playback.failures == 0, "not skipped")
        #expect(rig.audio.played.last?.from == 60)
        #expect(rig.music.calls.filter { $0.hasPrefix("stream a") }.count == 2, "resolved again to stream")
        await rig.soundStarts()
        #expect(await rig.scrobblers[0].nowPlaying == ["a"], "one play")

        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged))
        await rig.settle()
        #expect(rig.audio.removedCopies == ["a-251", "a-251"], "the copy kept as it streamed goes too")
        #expect(rig.player.current?.id == "b", "the stream failing too skips")
    }

    @Test func aRetryThatFailsBeforeItSoundsKeepsThePlay() async throws {
        let rig = await started().play(songs("a", "b"))
        rig.audio.currentTime = 60
        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged, fromCopy: true))
        await rig.settle()
        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged, fromCopy: true))
        await rig.settle()
        #expect(rig.player.current?.id == "a")
        await rig.soundStarts()
        #expect(await rig.scrobblers[0].nowPlaying == ["a"], "one play")
    }

    @Test func aSongThatFailsWhilePausedNeverStartsAnother() async throws {
        let rig = await started().play(songs("a", "b"))
        rig.audio.currentTime = 42
        rig.player.setPaused(true)
        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged))
        await rig.settle()
        #expect(!rig.player.isPlaying && !rig.player.isBuffering && rig.audio.played.count == 1)
        #expect(rig.player.current?.id == "a" && rig.player.currentTime == 42)
        rig.player.togglePlayPause()
        await rig.settle()
        #expect(rig.audio.played.last?.from == 42, "Play tries it again")
        await rig.soundStarts()
        #expect(await rig.scrobblers[0].nowPlaying == ["a"], "one play")
    }

    @Test func aLosslessCopyThatFailsWhilePausedReloadsPaused() async {
        let rig = await started().play(songs("losslesspaused", "b"))
        rig.player.stream?.itag = Monochrome.itag
        rig.audio.currentTime = 42
        rig.player.setPaused(true)
        #expect(rig.player.losslessFailed(.cutOff, counts: false))
        await rig.settle()
        #expect(rig.audio.played.last?.paused == true && rig.audio.played.last?.from == 42)
        await rig.soundStarts()
        #expect(!rig.player.isPlaying && !rig.player.isBuffering)
    }

    @Test func aLosslessCopyCutOffWaitsForTheConnectionRatherThanSkipping() async {
        let rig = await started().play(songs("losslesscutoff", "b"))
        rig.player.stream?.itag = Monochrome.itag
        rig.audio.currentTime = 42
        rig.music.set { $0.failing = ["losslesscutoff"] }
        #expect(rig.player.losslessFailed(.cutOff, counts: false))
        await rig.settle()
        #expect(rig.player.current?.id == "losslesscutoff" && rig.player.isPlaying)
        #expect(rig.player.playback.reopen?.tries == 1 && rig.player.currentTime == 42)
        rig.player.stop()
    }

    @Test func aLosslessCopyCutOffMovesOnFromASongYouTubeRefusesForGood() async {
        let rig = await started().play(songs("losslessgone", "b"))
        rig.player.stream?.itag = Monochrome.itag
        rig.music.set { $0.refused = ["losslessgone"] }
        #expect(rig.player.losslessFailed(.cutOff, counts: false))
        await rig.settle()
        #expect(rig.player.current?.id == "b" && rig.player.isPlaying)
    }

    @Test func onlyAStreamThatFailedToPlayLosesItsCopy() async throws {
        let rig = await started()
        rig.music.set { $0.failing = ["a"] }
        await rig.play(songs("a", "b"))
        #expect(rig.player.current?.id == "b", "a never resolved")
        rig.player.handle(.dropped(id: try #require(rig.playing).id))
        #expect(rig.audio.removedCopies.isEmpty)
    }

    @Test func aQueuedSongThatFailsToOpenLosesItsCopy() async throws {
        let rig = await started().play(songs("a", "b"))
        await rig.tick(at: 186)
        rig.player.handle(.failed(id: try #require(rig.audio.next).id, failure: .damaged, fromCopy: true))
        #expect(rig.audio.removedCopies == ["b-251"])
        #expect(rig.player.current?.id == "a", "the song playing plays on")
    }

    @Test func stopsOnASongThatKeepsDropping() async throws {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        await rig.play(songs("a", "b"))
        rig.player.playback.reopen = ("a", PlayerController.maxReopens)
        rig.audio.currentTime = 42
        rig.player.handle(.dropped(id: try #require(rig.playing).id))
        #expect(await toasts.next() == "Lost the connection. Press play to carry on.")
        #expect(!rig.player.isPlaying && !rig.player.isBuffering && rig.player.current?.id == "a")
        #expect(rig.player.currentTime == 42)

        rig.player.togglePlayPause()
        await rig.settle()
        #expect(rig.audio.played.last?.from == 42, "Play carries on")
    }

    @Test func holdsASongWhoseOutputCouldNotStart() async throws {
        let rig = await started().play(songs("a", "b"))
        rig.audio.currentTime = 42
        rig.player.handle(.outputFailed(id: try #require(rig.playing).id))
        #expect(rig.player.current?.id == "a" && rig.player.playback.failures == 0, "not skipped as a song that can't play")
        #expect(rig.player.isPlaying && rig.player.currentTime == 42)

        rig.player.startCurrent()
        await rig.settle()
        #expect(rig.audio.played.last?.from == 42)
        #expect(rig.music.calls.filter { $0.hasPrefix("stream a") }.count == 1, "its stream kept")
    }

    @Test func stopsOnASongWhoseOutputKeepsRefusing() async throws {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        await rig.play(songs("a", "b"))
        rig.player.playback.reopen = ("a", PlayerController.maxOutputReopens)
        rig.audio.currentTime = 42
        rig.player.handle(.outputFailed(id: try #require(rig.playing).id))
        #expect(await toasts.next() == "The audio output couldn't start. Press play to carry on.")
        #expect(!rig.player.isPlaying && rig.player.current?.id == "a" && rig.player.currentTime == 42)
    }

    @Test func stopsQuietlyOnADropWhilePaused() async throws {
        let rig = await started().play(songs("a"))
        rig.player.togglePlayPause()
        rig.player.handle(.dropped(id: try #require(rig.playing).id))
        #expect(!rig.player.isPlaying && !rig.player.isBuffering)
        #expect(rig.player.playback.reopening("a"))
    }

    @Test func keepsTheQueuedStreamOfADroppedNextSong() async throws {
        let rig = await started().play(songs("a", "b"))
        await rig.tick(at: 186)
        let next = try #require(rig.audio.next)
        rig.player.handle(.dropped(id: next.id))
        rig.player.handle(.finished)
        await rig.settle()
        #expect(rig.player.current?.id == "b")
        #expect(rig.music.calls.filter { $0 == "stream b" }.count == 1, "played from the stream queued")
    }

    @Test func carriesOnARefusedStreamFromAnotherClient() async throws {
        let rig = await started()
        rig.player.play(songs("a"))
        await rig.settle()
        let item = try #require(rig.playing)
        _ = try await item.refresh(false)
        _ = try await item.refresh(true)
        #expect(Array(rig.music.calls.suffix(3)) == ["stream a 251", "cut off VISIONOS", "stream a 251"], "in the same format")
    }

    @Test func stopsAfterThreeSongsInARowFailPartway() async throws {
        let rig = await started()
        rig.player.play(songs("a", "b", "c", "d"))
        try await soundThenFail(["a", "b", "c"], rig)
        #expect(rig.player.current?.id == "c", "as when googlevideo cuts every client off")
        #expect(!rig.player.isPlaying && !rig.player.isBuffering)
    }

    @Test func aSkipRestartsTheRunOfFailures() async throws {
        let rig = await started()
        rig.player.play(songs("a", "b", "c", "d", "e"))
        try await soundThenFail(["a", "b"], rig)
        rig.player.next()
        try await soundThenFail(["d"], rig)
        #expect(rig.player.current?.id == "e" && rig.player.isPlaying)
    }

    @Test func aSongPlayedThroughRestartsTheRun() async throws {
        let rig = await started()
        rig.player.play(songs("a", "b", "c", "d", "e"))
        try await soundThenFail(["a", "b"], rig)
        await rig.soundStarts()
        rig.player.handle(.finished)
        try await soundThenFail(["d"], rig)
        #expect(rig.player.current?.id == "e" && rig.player.isPlaying)
    }

    /// Each of `ids` in turn starts to sound, then fails.
    private func soundThenFail(_ ids: [String], _ rig: Rig) async throws {
        for id in ids {
            await rig.settle()
            #expect(rig.player.current?.id == id)
            await rig.soundStarts()
            rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged))
        }
        await rig.settle()
    }

    /// YTMAudio can't see YTMCore, so its refresh count is checked against the clients here.
    @Test func refreshesOncePerPlainURLClientThenTheTokenPath() {
        #expect(StreamLoader.maxRefreshes == ClientProfile.plainStreamClients.count + 1)
    }

    /// The play cache can't see Monochrome, so its lossless keys are checked against Monochrome's own here
    @Test func thePlayCacheKnowsLosslessKeys() {
        #expect(DownloadedSong.key(videoId: "x", itag: Monochrome.itag).hasSuffix(AudioCache.losslessSuffix))
        #expect(!DownloadedSong.key(videoId: "x", itag: 251).hasSuffix(AudioCache.losslessSuffix))
    }

    /// The loader can't ask the allowlist, so the second host it builds is checked against it here
    @Test func secondStreamHostIsAllowed() throws {
        let url = try #require(URL(string: "https://rr1---sn-aa1.googlevideo.com/videoplayback?itag=251&mn=sn-aa1%2Csn-bb2&fvip=4"))
        #expect(HostAllowlist.allows(try #require(StreamLoader.secondHost(url))))
    }

    @Test func failingLocalFileKeepsOtherPrefetchedStreams() async throws {
        let rig = await started()
        rig.player.downloads.index.songs["a"] = DownloadedSong(track: song("a"), stream: FakeMusic.stream("a"), added: .now)
        await rig.play(songs("a", "b"))
        #expect(rig.player.stream?.url.isFileURL == true)
        // Seed a cached prefetched stream for track b
        let epoch = rig.player.prefetcher.epoch
        let stored = rig.player.prefetcher.store("b", .init(stream: FakeMusic.stream("b"), resolvedAt: .now, epoch: epoch))
        #expect(stored)
        #expect(rig.player.prefetcher.has("b"))

        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged))
        await rig.settle()
        #expect(rig.player.prefetcher.has("b"), "a single broken local file must not wipe unrelated prefetched streams")
    }

    @Test func aRefusalBeforeTheLinkRunsOutIsTheHostsDoing() {
        #expect(PlayerController.losslessOutcome(of: .refused, expiry: .now + 60) == .expired)
        #expect(PlayerController.losslessOutcome(of: .refused, expiry: .now + 3600) == .cutOff, "counted, so three rest the host")
        #expect(PlayerController.losslessOutcome(of: .refused, expiry: nil) == .cutOff)
    }
}
