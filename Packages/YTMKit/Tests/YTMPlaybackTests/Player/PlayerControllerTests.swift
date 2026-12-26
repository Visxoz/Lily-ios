import Foundation
import Observation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct PlayerControllerTests {
    @Test func changingSongsOnlyWakesRowsFollowingTheOldOrNewSlots() {
        let player = Rig().player
        player.current = song("0")
        let rows = (0..<500).map { number in
            let change = ObservedChange()
            withObservationTracking { _ = player.isCurrent(String(number)) } onChange: { change.mark() }
            return change
        }
        player.current = song("0", album: "new")
        let metadataChanges = rows.count(where: \.happened)
        #expect(metadataChanges == 0)
        player.current = song("327")
        #expect(!player.isCurrent("0") && player.isCurrent("327"))
        #expect(rows[0].happened && rows[327].happened)
        let songChanges = rows.count(where: \.happened)
        #expect(songChanges < rows.count / 4)

        let cleared = ObservedChange()
        withObservationTracking { _ = player.isCurrent("327") } onChange: { cleared.mark() }
        player.current = nil
        #expect(cleared.happened && !player.isCurrent("327"))
    }

    @Test func followsTheSoundOnlyWhileTheCurrentSongAdvances() async throws {
        let rig = await started()
        let player = rig.player
        player.play(songs("a", "b"))
        await rig.settle()
        #expect(rig.audio.onProgress == nil)
        await rig.soundStarts()
        let tick = try #require(rig.audio.onProgress)
        let id = try #require(rig.playing?.id)
        rig.audio.currentTime = 1
        tick(id)
        rig.audio.currentTime = 1.5
        tick("replaced")
        #expect(player.recorder.heardSeconds == 0)
        tick(id)
        #expect(player.recorder.heardSeconds == 0.5)
        player.handle(.buffering(true))
        #expect(rig.audio.onProgress == nil)
        player.handle(.buffering(false))
        #expect(rig.audio.onProgress != nil)
        for speed in Settings.speeds {
            rig.settings.value.speed = speed
            player.applySpeed()
            #expect(rig.audio.onProgress != nil)
        }
        rig.settings.value.speed = 1
        player.applySpeed()
        #expect(rig.audio.onProgress != nil)
        player.setPaused(true)
        #expect(rig.audio.onProgress == nil)
        rig.audio.currentTime = 2
        tick(id)
        #expect(player.recorder.heardSeconds == 0.5)
        player.setPaused(false)
        #expect(rig.audio.onProgress != nil)
        player.stop()
        #expect(rig.audio.onProgress == nil)
    }

    @Test func aStalledLastBufferQueuesEditsWithoutWaitingForAnotherTick() async throws {
        let rig = await started().play(songs("a", "b"))
        let player = rig.player
        await rig.tick(at: 199.75)
        #expect(rig.audio.next?.id.hasPrefix("b#") == true)
        player.handle(.buffering(true))
        player.playNext(songs("c"))
        await rig.settle()
        let edited = try #require(rig.audio.next)
        #expect(edited.id.hasPrefix("c#"))
        let previous = rig.audio.log.count
        player.handle(.nextDropped)
        await rig.settle()
        #expect(rig.audio.log.dropFirst(previous).contains { $0.hasPrefix("next c#") })
        #expect(rig.audio.next?.id.hasPrefix("c#") == true)
        #expect(player.isBuffering && rig.audio.onProgress == nil)
        player.setSleepTimer(.endOfSong)
        #expect(rig.audio.next == nil)
        player.setSleepTimer(nil)
        await rig.settle()
        #expect(rig.audio.next?.id.hasPrefix("c#") == true)
        player.handle(.buffering(false))
        #expect(rig.audio.onProgress != nil)
    }

    @Test func playsAnAlbumGaplesslyRecordingEachPlayOnce() async throws {
        let rig = await started()
        let album = [song("a", album: "x", number: 1), song("b", album: "x", number: 2), song("c", album: "x", number: 3)]
        rig.player.play(album)
        #expect(rig.player.isBuffering && rig.player.isPlaying)
        await rig.settle()
        let first = try #require(rig.playing)
        #expect(first.id.hasPrefix("a#"))
        #expect(first.loudnessDB == -3, "turned down by YouTube's loudness")
        await rig.soundStarts()
        #expect(!rig.player.isBuffering)
        #expect(rig.history.history.tracks.map(\.id) == ["a"])
        #expect(rig.music.calls.contains("stream b"), "the next stream is resolved ahead")
        let warmed = try #require(rig.audio.warmed.last, "and its start fetched")
        #expect(warmed.id.hasPrefix("b#") && warmed.cacheKey.hasPrefix("b-"))

        await rig.tick(at: 170)
        #expect(rig.audio.next == nil, "not yet")
        await rig.tick(at: 186)
        let next = try #require(rig.audio.next)
        #expect(next.id.hasPrefix("b#"))
        #expect(rig.audio.nextTransition == .gapless, "an album in order runs straight on")
        #expect(rig.music.calls.filter { $0 == "stream b" }.count == 1, "queued from the prefetched stream")

        rig.player.handle(.advanced(id: next.id))
        await rig.settle()
        #expect(rig.player.current?.id == "b")
        #expect(rig.player.queue.currentIndex == 1)
        #expect(rig.history.history.tracks.map(\.id) == ["b", "a"])
        #expect(rig.audio.played.count == 1, "nothing loaded afresh")
        for scrobbler in rig.scrobblers {
            #expect(await scrobbler.nowPlaying == ["a", "b"], "each service hears of each play")
        }
    }

    @Test func fadesIntoSongsOfAnotherAlbumWithCrossfadeOn() async {
        let rig = await started()
        rig.settings.value.crossfade = true
        await rig.play([song("a", album: "x", number: 1), song("b", album: "y", number: 1)])
        await rig.tick(at: 176)
        #expect(rig.audio.next?.id.hasPrefix("b#") == true, "queued earlier by the fade and the silence it may cut")
        #expect(rig.audio.nextTransition == .crossfade(6, .equalPower))
    }

    @Test func previousRestartsAfterThreeSecondsAsANewPlay() async {
        let rig = await started().play(songs("a", "b"), startAt: 1)
        rig.audio.currentTime = 10
        rig.player.previous()
        await rig.settle()
        #expect(rig.audio.seeks == [0])
        #expect(rig.player.current?.id == "b")
        #expect(await rig.scrobblers[0].nowPlaying == ["b", "b"], "starting over is a new play")
        rig.audio.currentTime = 1
        rig.player.previous()
        await rig.settle()
        #expect(rig.player.current?.id == "a")
    }

    @Test func retriesAPremiumStreamOnTheFreeOneWithoutASecondPlay() async throws {
        let rig = await signedIn { $0.premium["a"] = true }
        rig.player.play(songs("a", "b"))
        await rig.settle()
        #expect(rig.player.stream?.isPremium == true)
        await rig.soundStarts()
        rig.audio.currentTime = 60
        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged))
        await rig.settle()
        let retry = try #require(rig.audio.played.last)
        #expect(retry.from == 60, "carries on from where the sound got to")
        #expect(rig.player.stream?.isPremium == false)
        #expect(rig.music.calls.contains("stream a"))
        await rig.soundStarts()
        #expect(await rig.scrobblers[0].nowPlaying == ["a"], "one play")
        #expect(rig.music.calls.filter { $0 == "report a" }.count == 1)
        #expect(rig.music.calls.filter { $0 == "suspect" }.count == 1, "the player is checked sooner")
    }

    @Test func stopsAfterThreeSongsInARowFail() async {
        let rig = await started()
        rig.music.set { $0.failing = ["a", "b", "c"] }
        var toasts = rig.player.toasts.makeAsyncIterator()
        rig.player.play(songs("a", "b", "c", "d"))
        await rig.settle()
        #expect(rig.player.current?.id == "c")
        #expect(!rig.player.isPlaying && !rig.player.isBuffering)
        #expect(await toasts.next() == "Couldn't play “Song a”: No audio.")
    }

    @Test func autoplayCarriesOnWithARadioOfTheLastSong() async {
        let rig = await started()
        rig.music.set { $0.radios["a"] = songs("a", "b", "c") }
        await rig.play(songs("a"))
        #expect(rig.player.queue.items.map(\.id) == ["a"], "not fetched at t=0 before halfway")
        await rig.tick(at: 100)
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "c"], "queued once past halfway, once each")

        rig.player.jump(to: 2)
        await rig.settle()
        await rig.soundStarts()
        rig.music.set { $0.radios["c"] = songs("d") }
        rig.player.handle(.finished)
        await rig.settle()
        #expect(rig.player.current?.id == "d", "the queue played out moves on to a radio")
    }

    @Test func startsARadioFromASong() async {
        let rig = await started()
        rig.music.set { $0.radios["a"] = songs("b", "a", "c", "b") }
        rig.player.startRadio(from: song("a"))
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "c"])
        #expect(rig.music.calls.filter { $0 == "radio a" }.count == 1, "autoplay doesn't ask for it again")
    }

    @Test func anUploadPlaysWithoutARadio() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.anyRadio = songs("b")
        }
        _ = await started(rig)
        rig.player.startRadio(from: Track(id: "u", title: "Upload", isUpload: true))
        await rig.settle()
        await rig.soundStarts()
        rig.player.handle(.finished)
        await rig.settle()
        #expect(rig.music.calls.contains("premium u") && !rig.music.calls.contains("stream u"), "played as an upload")
        #expect(rig.player.queue.items.map(\.id) == ["u"])
        #expect(!rig.music.calls.contains { $0.hasPrefix("radio") }, "YouTube makes no radio of an upload, nor autoplay")
    }

    @Test func anEpisodePlaysAloneAndUnscrobbled() async {
        let rig = await started()
        rig.music.set { $0.anyRadio = songs("b") }
        var episode = song("e")
        episode.episode = "Nov 17"
        rig.player.startRadio(from: episode)
        await rig.settle()
        await rig.soundStarts()
        // Past half, so the play counts
        rig.tick(through: 0...150)
        rig.player.setPaused(true)
        await rig.settle()
        rig.player.handle(.finished)
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["e"])
        #expect(!rig.music.calls.contains { $0.hasPrefix("radio") }, "no radio of it, nor autoplay after it")
        #expect(rig.history.history.tracks.map(\.id) == ["e"], "kept in the history")
        #expect(await rig.scrobblers[0].nowPlaying.isEmpty)
        #expect(await rig.scrobblers[0].scrobbled.isEmpty)
        #expect(rig.player.replay.stats.isEmpty, "nor in Replay")
    }

    @Test func aSongPastTheHalfIsScrobbled() async {
        let rig = await started().play([song("a")])
        rig.tick(through: 0...150)
        await rig.settle()
        #expect(await rig.scrobblers[0].scrobbled == ["a"], "as the episode above would be")
        #expect(!rig.player.replay.stats.isEmpty)
    }

    @Test func shuffleCyclesThroughSmartShuffleAndBack() async {
        let rig = await started()
        rig.music.set { $0.anyRadio = (0..<12).map { song("r\($0)") } }
        let own = (0..<20).map { song("\($0)") }
        rig.player.play(own)
        await rig.settle()
        rig.player.cycleShuffle()
        #expect(rig.settings.value.shuffle == .on)
        #expect(rig.player.queue.current?.id == "0" && rig.player.queue.items.map(\.id) != own.map(\.id))
        rig.player.cycleShuffle()
        await rig.settle()
        #expect(rig.settings.value.shuffle == .smart)
        #expect(!rig.player.queue.recommendedIndices.isEmpty, "recommendations mixed in")
        rig.player.cycleShuffle()
        #expect(rig.settings.value.shuffle == .off)
        #expect(rig.player.queue.items.map(\.id) == own.map(\.id), "taken out, and the order restored")
    }

    @Test func countsSeeksOnlyWithASong() async {
        let rig = await started()
        rig.player.seek(to: 10)
        #expect(rig.player.lastSeek.count == 0, "nothing to seek in")
        rig.player.play(songs("a"))
        await rig.settle()
        rig.player.seek(to: 30)
        rig.player.seek(to: 30)
        #expect(rig.player.lastSeek == Seek(count: 2, to: 30), "the same place again still counts")
        #expect(rig.audio.seeks.suffix(2) == [30, 30])
    }

    @Test func aSeekKeepsWhenItWasMade() async {
        let rig = await started().play(songs("a"))
        rig.player.setPaused(true)
        let before = ContinuousClock.now
        rig.player.seek(to: 30)
        let after = ContinuousClock.now
        let seek = rig.player.lastSeek
        #expect(before <= seek.at && seek.at <= after)
        #expect(rig.player.currentTime == 30, "there while paused, so nothing has to hold the place for long")
    }

    @Test func aQueueEditDropsTheQueuedSongNoLongerNext() async {
        let rig = await started().play(songs("a", "b", "c"))
        await rig.tick(at: 190)
        #expect(rig.audio.next?.id.hasPrefix("b#") == true)
        rig.player.moveQueue(fromOffsets: [2], toOffset: 1)
        #expect(rig.audio.next == nil)
        rig.player.onTick()
        await rig.settle()
        #expect(rig.audio.next?.id.hasPrefix("c#") == true)
    }

    @Test func addsToTheQueueSayingSo() async {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        rig.player.addToQueue(songs("a"))
        await rig.settle()
        #expect(rig.player.current?.id == "a", "an empty queue starts playing")
        rig.player.addToQueue(songs("c"))
        rig.player.playNext(songs("b1", "b2"))
        #expect(rig.player.queue.items.map(\.id) == ["a", "b1", "b2", "c"])
        #expect(await toasts.next() == "Added “Song c” to the queue")
        #expect(await toasts.next() == "2 songs play next")
    }

    @Test func aMediaServicesResetRebuildsAndCarriesOnWithoutASecondPlay() async throws {
        let rig = await started().play(songs("a", "b"))
        rig.audio.currentTime = 42
        rig.player.mediaServicesReset()
        await rig.settle()
        #expect(rig.audio.log.suffix(3).map { $0.prefix(4) } == ["rebu", "stop", "play"], "loaded once the graph is new")
        let played = try #require(rig.audio.played.last)
        #expect(played.item.id.hasPrefix("a#") && played.from == 42)
        await rig.soundStarts()
        #expect(rig.history.history.tracks.map(\.id) == ["a"])
    }

    @Test func aMediaServicesResetWhilePausedStaysPaused() async throws {
        let rig = await started().play(songs("a", "b"))
        rig.audio.currentTime = 42
        rig.player.setPaused(true)
        rig.player.mediaServicesReset()
        await rig.settle()
        let reloaded = try #require(rig.audio.played.last)
        #expect(rig.audio.played.count == 2 && reloaded.paused && reloaded.from == 42)
        await rig.soundStarts()
        #expect(!rig.player.isPlaying && !rig.player.isBuffering)
        rig.player.togglePlayPause()
        await rig.settle()
        #expect(rig.player.isPlaying && rig.audio.played.count == 2)
        #expect(await rig.scrobblers[0].nowPlaying == ["a"], "one play")
    }

    @Test(arguments: [true, false])
    func onlyAPauseMadeWhileAutoplaysRadioLoadsKeepsItPaused(afterNext: Bool) async {
        let rig = await started()
        rig.music.set {
            $0.radios["a"] = songs("a", "b")
            $0.held = ["radio a"]
        }
        rig.player.play(songs("a"))
        await rig.soundStartsUnsettled()
        if !afterNext { rig.player.setPaused(true) }
        rig.player.next()
        if afterNext { rig.player.setPaused(true) }
        await rig.yieldToTasks()
        rig.music.release("radio a")
        await rig.settle()
        #expect(rig.player.current?.id == "b")
        #expect(rig.player.isPlaying != afterNext && rig.audio.played.last?.paused == afterNext)
    }

    @Test func normalisationChangesTheSongPlayingAndKeepsTheOneQueued() async throws {
        let rig = await started().play([song("a", album: "x", number: 1), song("b", album: "x", number: 2)])
        #expect(rig.audio.normalise == 1)
        await rig.tick(at: 186)
        let queued = try #require(rig.audio.next)
        rig.settings.value.normalise = .off
        rig.player.apply(rig.settings.value)
        #expect(rig.audio.normalise == nil, "the engine applies it to what plays now")
        #expect(rig.audio.next?.id == queued.id, "the next song stays queued")
        rig.settings.value.normalise = .quiet
        rig.player.apply(rig.settings.value)
        #expect(rig.audio.normalise == 0.5, "6 dB under Normal")
    }

    @Test func headphoneSettingsReachTheAudio() async {
        let rig = await started()
        rig.settings.value.crossfeed = .strong
        rig.settings.value.reverbMix = 0.8
        rig.settings.value.widen = true
        rig.settings.value.mono = true
        rig.settings.value.balance = -0.25
        rig.player.apply(rig.settings.value)
        #expect(rig.audio.crossfeed == 0.414_5 && rig.audio.widen && rig.audio.mono && rig.audio.balance == -0.25)
        #expect(rig.audio.reverbMix == 0.8)
    }

    @Test func turnsQuietSongsUp() throws {
        var stream = FakeMusic.stream("q")
        stream.loudnessDb = -2
        let item = try PlayerController.audioItem(
            id: "q#1", videoId: "q", upload: false, stream: stream, chooser: Rig().player.chooser, quality: .high, signedIn: false,
            local: false
        )
        #expect(item.loudnessDB == 2)
    }

    @Test func anUploadKeepsItsMarkWhenItsURLIsRefreshed() async throws {
        let music = FakeMusic()
        let item = try PlayerController.audioItem(
            id: "u#1", videoId: "u", upload: true, stream: FakeMusic.stream("u"), chooser: StreamChooser(music: music), quality: .high,
            signedIn: true, local: false
        )
        _ = try await item.refresh(false)
        #expect(music.calls == ["suspect", "premium u"], "only the signed-in web client")
    }

    @Test func pullsTheBufferedFractionOfTheSongLoaded() async {
        let rig = await started()
        rig.audio.bufferedFraction = 0.4
        #expect(rig.player.bufferedFraction == 0, "nothing loaded")
        rig.player.play(songs("a"))
        await rig.settle()
        rig.audio.bufferedFraction = 0.4
        #expect(rig.player.bufferedFraction == 0.4)
    }

    @Test func shuffleOnAPageHeaderPlaysTheWholePlaylistShuffled() async {
        let rig = await started()
        rig.music.set { $0.radios["PLall"] = (0..<30).map { song("\($0)") } }
        let page = Page(header: PageHeader(title: "Artist", shufflePlaylistId: "PLall"), sections: [.tracks(TrackSection(title: "", tracks: songs("0", "1"), mode: .section))])
        await rig.player.play(page, shuffle: true)
        await rig.settle()
        #expect(rig.player.queue.count == 30)
        #expect(rig.settings.value.shuffle == .on, "Shuffle turns shuffle on")
    }

    @Test func loadsLyricsWhileShown() async {
        let rig = await started()
        rig.music.set { $0.lyrics["a"] = Lyrics(lines: ["la"]) }
        rig.player.play(songs("a", "b"))
        await rig.settle()
        #expect(rig.player.lyrics == .idle, "not asked for until shown")
        rig.player.showsLyrics = true
        await rig.player.lyricsLoad?.value
        #expect(rig.player.lyrics == .loaded(Lyrics(lines: ["la"])))
        rig.player.next()
        await rig.settle()
        await rig.player.lyricsLoad?.value
        #expect(rig.player.lyrics == .unavailable)
    }

    @Test func fetchesAheadTheLyricsOfWhatWillPlay() async {
        let rig = await started()
        rig.player.songVersions.found(song("s"), for: "v")
        rig.player.songVersions.found(song("t"), for: "w")
        rig.player.downloads.index.songs = ["w": downloaded(song("w", video: true))]
        rig.player.showsLyrics = true
        rig.player.prefetchLyrics(of: song("v", video: true))
        rig.player.prefetchLyrics(of: song("w", video: true))
        await rig.yieldToTasks()
        let asked = rig.music.calls.filter { $0.hasPrefix("lyrics") }
        #expect(asked.contains("lyrics s"), "a streamed video's song version, which plays in its place")
        #expect(asked.contains("lyrics w") && !asked.contains("lyrics t"), "a downloaded video, which stays")
    }

    @Test func aBlockedSongVersionLeavesTheVideoToPlay() async {
        let rig = await started()
        rig.player.songVersions.found(song("s"), for: "v")
        rig.settings.value.blockedSongs = [Card(kind: .song, id: "s", title: "", subtitle: "")]
        #expect(rig.player.songVersion(for: "v") == nil)
        rig.player.showsLyrics = true
        rig.player.prefetchLyrics(of: song("v", video: true))
        await rig.yieldToTasks()
        let asked = rig.music.calls.filter { $0.hasPrefix("lyrics") }
        #expect(asked.contains("lyrics v") && !asked.contains("lyrics s"))
    }

    @Test func preparesTheAudioEngineWhileOnlineStreamResolves() async {
        let rig = await started()
        rig.music.set { $0.held = ["a"] }
        rig.player.play(songs("a"))
        await rig.yieldToTasks()
        #expect(rig.audio.prepares == 1, "engine wakes while the stream resolves")
        rig.music.release("a")
        await rig.settle()

        rig.player.downloads.follow(online: false, metered: false)
        rig.player.play(songs("b"))
        await rig.settle()
        #expect(rig.audio.prepares == 1, "skipped offline where uncached songs fail")
    }

    @Test func stopCancelsMarkersLoadAndSmartShuffleTaskCancelsOnQueueChangeAndDisable() async throws {
        let rig = await started()
        rig.music.set {
            $0.held = ["markers a", "radio a"]
            $0.anyRadio = songs("r1", "r2")
        }
        await rig.play(songs("a", "b", "c", "d", "e"))
        rig.player.loadMarkers()
        await rig.yieldToTasks()
        let markersTask = try #require(rig.player.markersLoad)
        #expect(rig.player.markersFor == "a")

        rig.player.stop()
        #expect(markersTask.isCancelled, "stop cancels in-flight markers load")
        #expect(rig.player.markersLoad == nil && rig.player.markersFor == nil, "cleared when markers had not loaded")
        rig.music.release("markers a")

        rig.music.set { $0.held = ["radio a", "radio b", "radio c", "radio d", "radio e"] }
        rig.settings.value.shuffle = .smart
        rig.player.apply(rig.settings.value)
        let firstTask = try #require(rig.player.smartShuffleTask)
        rig.settings.value.shuffle = .off
        rig.player.apply(rig.settings.value)
        #expect(firstTask.isCancelled && rig.player.smartShuffleTask == nil, "turning off Smart Shuffle cancels radio task")

        rig.settings.value.shuffle = .smart
        rig.player.apply(rig.settings.value)
        let secondTask = try #require(rig.player.smartShuffleTask)
        rig.player.play(songs("z"))
        #expect(secondTask.isCancelled, "replacing the queue cancels Smart Shuffle radio task")
        for id in ["a", "b", "c", "d", "e"] { rig.music.release("radio \(id)") }
    }

    @Test func withKnownDurationFallsThroughToDownloadsForCurrentWhenStreamUnknown() async {
        let rig = await started()
        let undated = Track(id: "a", title: "Undated", duration: nil)
        rig.player.downloads.index.songs["a"] = downloaded(undated)
        rig.player.current = undated
        rig.player.stream = nil
        rig.player.duration = 0
        #expect(rig.player.withKnownDuration(undated).duration == 200)
    }
}

/// YTMCore can't see YTMAudio, so its bands are checked against the engine's here.
@Test func settingsKeepAGainForEveryEqualiserBand() {
    #expect(Settings.equaliserFrequencies == EqualiserBands.frequencies)
}
