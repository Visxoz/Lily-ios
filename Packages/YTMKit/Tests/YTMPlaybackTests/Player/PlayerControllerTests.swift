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
        rig.settings.value.speed = 0.5
        player.applySpeed()
        #expect(rig.audio.onProgress == nil)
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

    @Test func fadesIntoSongsOfAnotherAlbumWithCrossfadeOn() async throws {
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
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.premium["a"] = true
        }
        await rig.player.start()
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

    @Test func aQueueEditDropsTheQueuedSongNoLongerNext() async throws {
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

    @Test func ratingTogglesAndADislikeSkips() async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        await rig.player.start()
        rig.player.play(songs("a", "b"))
        await rig.settle()
        rig.player.rate(.like)
        #expect(rig.player.rating == .like)
        rig.player.rate(.like)
        #expect(rig.player.rating == .none, "liked again takes it back")
        rig.player.rate(.dislike)
        await rig.settle()
        #expect(rig.player.current?.id == "b")
        // Each rating is sent on its own task, so taps this close may arrive in any order.
        #expect(rig.music.calls.filter { $0.hasPrefix("rate") }.sorted() == ["rate a DISLIKE", "rate a INDIFFERENT", "rate a LIKE"])
    }

    @Test func likingASongNotPlayingThatItsRowShowsLikedTakesItBack() async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        await rig.player.start()
        rig.player.play(songs("a"))
        await rig.settle()
        var liked = song("b")
        liked.rating = .like
        rig.player.rate(.like, track: liked)
        #expect(rig.settings.rating(of: liked) == Rating.none, "this session's rating beats the row's")
        rig.player.rate(.dislike, track: liked)
        #expect(rig.settings.rating(of: liked) == .dislike)
        await rig.settle()
        #expect(rig.music.calls.filter { $0.hasPrefix("rate") }.sorted() == ["rate b DISLIKE", "rate b INDIFFERENT"])
        #expect(rig.player.current?.id == "a", "only the playing song is skipped")
    }

    @Test(arguments: [true, false]) func dislikingAQueuedSongLeavesItOutOnlyWhenSkipping(skip: Bool) async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        await rig.player.start()
        rig.settings.value.skipDisliked = skip
        rig.player.apply(rig.settings.value)
        rig.player.play(songs("a", "b", "c"))
        await rig.settle()
        rig.player.rate(.dislike, track: song("b"))
        #expect(rig.player.queue.items.map(\.id) == (skip ? ["a", "c"] : ["a", "b", "c"]))
        #expect(rig.player.current?.id == "a")
    }

    @Test func turningOnSkipDislikedLeavesOutQueuedDislikesButNotThePlayingSong() async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        await rig.player.start()
        rig.settings.value.skipDisliked = false
        rig.player.apply(rig.settings.value)
        var listed = song("b")
        listed.rating = .dislike
        var undone = song("d")
        undone.rating = .dislike
        rig.player.play([song("a"), listed, song("c"), undone])
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "c", "d"], "nothing left out while off")
        rig.settings.ratings = ["a": .dislike, "c": .dislike, "d": Rating.none]
        rig.settings.value.skipDisliked = true
        rig.player.apply(rig.settings.value)
        #expect(rig.player.queue.items.map(\.id) == ["a", "d"])
        #expect(rig.player.current?.id == "a")
    }

    @Test func aDislikeFoundAsASongPlaysSkipsItUnlessPickedByHand() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.ratings["a"] = .dislike
            $0.ratings["b"] = .dislike
        }
        await rig.player.start()
        await rig.play(songs("a", "b", "c"), startAt: 0)
        await rig.player.ratingLoad?.value
        await rig.settle()
        #expect(rig.player.current?.id == "a", "picked")
        #expect(rig.settings.ratings["a"] == .dislike, "kept, as its row didn't say")
        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        await rig.player.ratingLoad?.value
        await rig.settle()
        #expect(rig.player.current?.id == "c")
        #expect(rig.player.queue.items.map(\.id) == ["a", "c"])
    }

    @Test(arguments: [false, true]) func aDislikeFoundAsTheFirstSongPlaysSkipsItUnlessItsRowWasTapped(tapped: Bool) async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.ratings["a"] = .dislike
        }
        await rig.player.start()
        rig.settings.value.skipDisliked = true
        await rig.play(songs("a", "b"), startAt: tapped ? 0 : nil)
        await rig.player.ratingLoad?.value
        await rig.settle()
        #expect(rig.player.current?.id == (tapped ? "a" : "b"), "the Play button picks nothing by hand")
    }

    /// Liked, then unliked behind the app's Undo, which sends nothing yet
    private func heldUnlike() async -> Rig {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        await rig.player.start()
        rig.player.play(songs("a", "b"))
        await rig.settle()
        rig.player.rate(.like)
        await rig.settle()
        rig.player.heldUnlikes["a"] = UUID()
        rig.player.showRating(.none, of: "a")
        return rig
    }

    @Test func aRatingLookupKeepsAHeldUnlike() async {
        let rig = await heldUnlike()
        rig.music.set { $0.ratings["a"] = .like }
        rig.player.loadRating(of: "a")
        await rig.player.ratingLoad?.value
        #expect(rig.player.rating == Rating.none)
        #expect(rig.settings.ratings["a"] == Rating.none)
    }

    @Test func likingAgainDropsAHeldUnlikeWithNoRequest() async {
        let rig = await heldUnlike()
        rig.player.rate(.like)
        await rig.settle()
        #expect(rig.player.rating == .like)
        #expect(rig.player.heldUnlikes.isEmpty)
        #expect(rig.music.calls.filter { $0.hasPrefix("rate") } == ["rate a LIKE"], "YouTube still has the like")
        rig.player.say("end")
        var said: [String] = []
        for await toast in rig.player.toasts {
            if toast == "end" { break }
            said.append(toast)
        }
        #expect(said.filter { $0 == "Added to your liked songs" }.count == 2, "the first like's and the held one's")
    }

    @Test func dislikingOverAHeldUnlikeSendsOnlyTheDislike() async {
        let rig = await heldUnlike()
        rig.player.rate(.dislike)
        await rig.settle()
        #expect(rig.player.heldUnlikes.isEmpty)
        #expect(rig.player.current?.id == "b")
        #expect(rig.music.calls.filter { $0.hasPrefix("rate") } == ["rate a LIKE", "rate a DISLIKE"])
    }

    @Test func dislikingTheLastSongDropsTheRadioAutoplayQueuedFromIt() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.radios["a"] = songs("x", "y")
        }
        await rig.player.start()
        await rig.play(songs("a"))
        await rig.tick(at: 100)
        rig.player.addToQueue(songs("z"))
        #expect(rig.player.queue.items.map(\.id) == ["a", "z", "x", "y"], "ahead of autoplay")
        rig.player.rate(.dislike)
        await rig.settle()
        #expect(rig.player.current?.id == "z", "a song the user queued still plays")
        #expect(rig.player.queue.items.map(\.id) == ["a", "z"])
    }

    @Test func dislikingTheLastSongDropsTheRadioAutoplayIsStillFetching() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.radios["a"] = songs("x", "y")
            $0.held = ["radio a"]
        }
        await rig.player.start()
        rig.player.play(songs("a"))
        await rig.soundStartsUnsettled()
        rig.audio.currentTime = 100
        rig.player.onTick()
        await rig.yieldToTasks()
        rig.player.addToQueue(songs("z"))
        rig.player.rate(.dislike)
        rig.music.release("radio a")
        await rig.settle()
        #expect(rig.player.current?.id == "z")
        #expect(rig.player.queue.items.map(\.id) == ["a", "z"], "the radio arriving late is dropped")
    }

    @Test func dislikingTheLastSongDropsSmartShufflePicksAmongItsRadio() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            // Else Smart Shuffle seeding from `a` brings only songs already queued
            $0.firstRadios["a"] = (0..<12).map { song("x\($0)") }
            $0.anyRadio = (0..<12).map { song("r\($0)") }
        }
        await rig.player.start()
        rig.settings.value.shuffle = .smart
        rig.player.apply(rig.settings.value)
        await rig.play(songs("a"))
        await rig.tick(at: 100)
        #expect(!rig.player.queue.recommendedIndices.isEmpty, "picks mixed into the radio")
        rig.player.rate(.dislike)
        await rig.settle()
        #expect(!rig.player.isPlaying)
        #expect(rig.player.queue.items.map(\.id) == ["a"])
    }

    @Test func dislikingASongPlayedAgainAfterItsRadioKeepsTheRadio() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.radios["a"] = songs("x", "y")
        }
        await rig.player.start()
        await rig.play(songs("a"))
        await rig.tick(at: 100)
        rig.player.next()
        await rig.settle()
        rig.player.previous()
        await rig.settle()
        #expect(rig.player.current?.id == "a")
        rig.player.rate(.dislike)
        await rig.settle()
        #expect(rig.player.current?.id == "x", "played on into, the radio is the user's now")
        #expect(rig.player.queue.items.map(\.id) == ["a", "x", "y"])
    }

    @Test func dislikingTheSongARadioWasStartedFromPlaysOnIntoIt() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.radios["a"] = songs("x", "y")
        }
        await rig.player.start()
        rig.player.startRadio(from: song("a"))
        await rig.settle()
        await rig.soundStarts()
        rig.player.rate(.dislike)
        await rig.settle()
        #expect(rig.player.current?.id == "x", "the radio was chosen")
        #expect(rig.player.queue.items.map(\.id) == ["a", "x", "y"])
    }

    /// Starts the radio of a, held back, and dislikes a once it sounds
    private func dislikedWhileItsRadioLoads(_ change: @Sendable (inout FakeMusic.State) -> Void = { _ in }) async -> Rig {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.radios["a"] = songs("x", "y")
            $0.held = ["radio a"]
            change(&$0)
        }
        await rig.player.start()
        // Else the disliked entry goes as the radio lands, as a blocked one does
        rig.settings.value.skipDisliked = false
        rig.player.startRadio(from: song("a"))
        await rig.soundStartsUnsettled()
        rig.player.rate(.dislike)
        await rig.yieldToTasks()
        #expect(!rig.player.isPlaying && rig.player.current?.id == "a", "stopped while the radio loads")
        #expect(rig.audio.outputHold == .waitingForMusic)
        return rig
    }

    @Test func dislikingTheSongARadioWasStartedFromPlaysOnIntoItWhenItLands() async {
        let rig = await dislikedWhileItsRadioLoads()
        rig.music.release("radio a")
        await rig.settle()
        #expect(rig.player.current?.id == "x" && rig.player.isPlaying)
        #expect(rig.player.queue.items.map(\.id) == ["a", "x", "y"])
    }

    @Test func aSkipWaitingOnARadioThatBringsNothingNeverFiresLater() async {
        let rig = await dislikedWhileItsRadioLoads { $0.radios["a"] = songs("a") }
        rig.music.release("radio a")
        await rig.settle()
        rig.player.addToQueue(songs("z"))
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.player.current?.id == "a")
        #expect(rig.player.queue.items.map(\.id) == ["a", "z"])
    }

    @Test func playingTheSongDislikedAgainLetsItsRadioLandWithoutASkip() async {
        let rig = await dislikedWhileItsRadioLoads()
        rig.player.setPaused(false)
        rig.music.release("radio a")
        await rig.settle()
        #expect(rig.player.current?.id == "a" && rig.player.isPlaying, "the user moved on")
        #expect(rig.player.queue.items.map(\.id) == ["a", "x", "y"])
    }

    @Test func aRadioFailingAfterADislikeOfItsSeedAsksForNoOther() async {
        let rig = await dislikedWhileItsRadioLoads { $0.failing = ["radio a"] }
        rig.music.release("radio a")
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.player.current?.id == "a")
        #expect(rig.music.calls.filter { $0 == "radio a" }.count == 1, "autoplay never asks from the song disliked")
    }

    @Test func dislikingTheLastSongAfterPreviousThenNextStillDropsItsRadio() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.radios["a"] = songs("x", "y")
        }
        await rig.player.start()
        await rig.play(songs("p", "a"), startAt: 1)
        await rig.tick(at: 100)
        #expect(rig.player.queue.items.map(\.id) == ["p", "a", "x", "y"])
        rig.audio.currentTime = 0
        rig.player.previous()
        await rig.settle()
        rig.player.next()
        await rig.settle()
        rig.player.rate(.dislike)
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.player.current?.id == "a", "playback never reached the radio")
        #expect(rig.player.queue.items.map(\.id) == ["p", "a"])
    }

    @Test func dislikingTheLastSongAfterPreviousThenNextDropsItsRadioStillOnItsWay() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.radios["a"] = songs("x", "y")
            $0.held = ["radio a"]
        }
        await rig.player.start()
        rig.player.play(songs("p", "a"), startAt: 1)
        await rig.soundStartsUnsettled()
        rig.audio.currentTime = 100
        rig.player.onTick()
        await rig.yieldToTasks()
        rig.player.previous()
        await rig.soundStartsUnsettled()
        rig.player.next()
        await rig.soundStartsUnsettled()
        rig.player.rate(.dislike)
        await rig.yieldToTasks()
        rig.music.release("radio a")
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.player.current?.id == "a", "the radio never joins")
        #expect(rig.player.queue.items.map(\.id) == ["p", "a"])
    }

    @Test func aSkipWaitsForItsRadioOnce() {
        var playback = PlaybackState()
        playback.extending = true
        playback.skipWaits = playback.generation
        let early = playback.skipDue()
        playback.extending = false
        let (landed, again) = (playback.skipDue(), playback.skipDue())
        playback.skipWaits = playback.generation
        playback.generation += 1
        let late = playback.skipDue()
        #expect(!early, "still on its way")
        #expect(landed && !again, "once")
        #expect(!late, "another song started meanwhile")
    }

    @Test func aSmartShuffleTopUpPlacingNothingLeavesTheQueueAlone() async {
        let rig = await started()
        rig.settings.value.shuffle = .smart
        rig.player.apply(rig.settings.value)
        rig.player.play(songs("a", "b", "c", "d", "e", "f"))
        await rig.settle()
        let change = ObservedChange()
        withObservationTracking { _ = rig.player.queue } onChange: { change.mark() }
        rig.player.topUpSmartShuffle()
        #expect(!change.happened, "the pool is dry, so nothing was placed")
        await rig.settle()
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
        rig.player.downloads.index.songs = ["w": DownloadedSong(track: song("w", video: true), stream: FakeMusic.stream("w"), added: .now)]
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

    @Test func defersRadioRatingAndLyricsUntilFirstSound() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.ratings["a"] = .like
            $0.lyrics["a"] = Lyrics(lines: ["la"])
            $0.radios["a"] = songs("b", "c")
        }
        _ = await started(rig)
        rig.player.afterStartDelay = .seconds(10)
        rig.player.showsLyrics = true
        rig.player.startRadio(from: song("a"))
        await rig.player.resolving?.value
        await rig.yieldToTasks()
        #expect(rig.playing?.id.hasPrefix("a#") == true)
        #expect(rig.player.playback.extending)
        #expect(rig.player.lyrics == .loading)
        #expect(!rig.music.calls.contains("radio a"))
        #expect(!rig.music.calls.contains("rating a"))
        #expect(!rig.music.calls.contains("lyrics a"))

        await rig.soundStarts()
        await rig.player.ratingLoad?.value
        await rig.player.lyricsLoad?.value
        #expect(rig.music.calls.filter { $0 == "radio a" }.count == 1)
        #expect(rig.music.calls.filter { $0 == "rating a" }.count == 1)
        #expect(rig.music.calls.filter { $0 == "lyrics a" }.count == 1)
        #expect(rig.player.rating == .like)
        #expect(rig.player.lyrics == .loaded(Lyrics(lines: ["la"])))
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "c"])
    }

    @Test func runsDeferredWorkAfterFallbackOnceWhenSoundIsSlow() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.ratings["a"] = .like
            $0.lyrics["a"] = Lyrics(lines: ["la"])
            $0.radios["a"] = songs("b")
        }
        _ = await started(rig)
        rig.player.afterStartDelay = .milliseconds(20)
        rig.player.showsLyrics = true
        rig.player.startRadio(from: song("a"))
        await rig.settle()
        await rig.player.ratingLoad?.value
        await rig.player.lyricsLoad?.value
        #expect(rig.player.rating == .like)
        #expect(rig.player.lyrics == .loaded(Lyrics(lines: ["la"])))
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"])

        await rig.soundStarts()
        #expect(rig.music.calls.filter { $0 == "radio a" }.count == 1)
        #expect(rig.music.calls.filter { $0 == "rating a" }.count == 1)
        #expect(rig.music.calls.filter { $0 == "lyrics a" }.count == 1)
    }

    @Test func changingSongsBeforeFirstSoundCancelsStaleDeferredWork() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.ratings["a"] = .like
            $0.ratings["b"] = .dislike
            $0.lyrics["b"] = Lyrics(lines: ["lb"])
        }
        _ = await started(rig)
        // Else b, reached by Next rather than picked, is skipped once its dislike loads
        rig.settings.value.skipDisliked = false
        rig.player.afterStartDelay = .milliseconds(40)
        rig.player.showsLyrics = true
        rig.player.play(songs("a", "b"))
        rig.player.next()
        await rig.player.resolving?.value
        await rig.soundStarts()
        await rig.player.ratingLoad?.value
        await rig.player.lyricsLoad?.value
        #expect(!rig.music.calls.contains("rating a") && !rig.music.calls.contains("lyrics a"))
        #expect(rig.player.rating == .dislike)
        #expect(rig.player.lyrics == .loaded(Lyrics(lines: ["lb"])))
    }

    @Test func choosingTheSameSongAgainBeforeFirstSoundStillLoadsItsRating() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.ratings["a"] = .like
        }
        _ = await started(rig)
        rig.player.afterStartDelay = .seconds(10)
        rig.player.play(songs("a"))
        rig.player.play(songs("a"))
        await rig.player.resolving?.value
        await rig.soundStarts()
        await rig.player.ratingLoad?.value
        #expect(rig.music.calls.filter { $0 == "rating a" }.count == 1)
        #expect(rig.player.rating == .like, "a liked song never shows unliked for its play")
    }

    @Test func aStaleAutoplayForAnExhaustedSeedNeverStopsTheSong() async {
        let rig = await started()
        await rig.play(songs("a"))
        rig.player.exhaustedAutoplaySeed = "a"
        rig.player.next(user: false)
        // Reloaded, as after a media services reset, before the autoplay task runs
        rig.player.restartCurrent()
        await rig.settle()
        #expect(rig.player.isPlaying, "the cancelled autoplay leaves the reloaded song playing")
    }

    @Test func cachedLyricsShowImmediatelyWithoutWaitingForSound() async {
        let rig = await started()
        rig.player.afterStartDelay = .seconds(10)
        let cached = Lyrics(lines: ["cached"])
        rig.player.lyricsCache.set(CachedLyrics(lyrics: cached, picked: LyricsPick()), for: "a")
        rig.player.showsLyrics = true
        rig.player.play(songs("a"))
        #expect(rig.player.lyrics == .loaded(cached))
        #expect(!rig.music.calls.contains("lyrics a"))
        rig.player.stop()
    }

    @Test func skippingBeforeFirstSoundFlushesTheDeferredRadioOnce() async {
        let rig = await started()
        rig.music.set { $0.radios["a"] = songs("b", "c") }
        rig.player.afterStartDelay = .seconds(10)
        rig.player.startRadio(from: song("a"))
        rig.player.next()
        await rig.player.autoplay?.value
        await rig.player.resolving?.value
        #expect(rig.player.current?.id == "b")
        #expect(rig.music.calls.filter { $0 == "radio a" }.count == 1)
        rig.player.stop()
    }

    @Test func retryingBeforeFirstSoundKeepsTheDeferredRadio() async throws {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.premium["a"] = true
            $0.radios["a"] = songs("b", "c")
        }
        _ = await started(rig)
        rig.player.afterStartDelay = .seconds(10)
        rig.player.startRadio(from: song("a"))
        await rig.player.resolving?.value
        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged))
        await rig.player.resolving?.value
        #expect(!rig.music.calls.contains("radio a"))
        await rig.soundStarts()
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "c"])
        #expect(rig.music.calls.filter { $0 == "radio a" }.count == 1)
    }

    @Test func stoppingOrHidingLyricsBeforeFirstSoundResetsLoadingAfterPriorSong() async {
        let rig = await started()
        rig.music.set {
            $0.lyrics["a"] = Lyrics(lines: ["la"])
            $0.lyrics["b"] = Lyrics(lines: ["lb"])
            $0.lyrics["c"] = Lyrics(lines: ["lc"])
        }
        rig.player.showsLyrics = true
        await rig.play(songs("a"))
        await rig.player.lyricsLoad?.value
        #expect(rig.player.lyrics == .loaded(Lyrics(lines: ["la"])))
        #expect(rig.player.lyricsLoad == nil)

        rig.player.afterStartDelay = .seconds(10)
        rig.player.play(songs("b"))
        #expect(rig.player.lyrics == .loading)
        rig.player.stop()
        #expect(rig.player.lyrics == .idle)

        rig.player.play(songs("c"))
        await rig.player.resolving?.value
        #expect(rig.player.lyrics == .loading)
        rig.player.showsLyrics = false
        await rig.soundStarts()
        #expect(rig.player.lyrics == .idle)
        #expect(!rig.music.calls.contains("lyrics c"))
    }

    @Test func intraQueueSkipBeforeFirstSoundFlushesDeferredRadio() async {
        let rig = await started()
        rig.music.set { $0.radios["a"] = songs("b", "c") }
        rig.player.afterStartDelay = .seconds(10)
        rig.player.startRadio(from: song("a"))
        rig.player.playNext(songs("x"))
        rig.player.next()
        await rig.player.extending?.value
        await rig.player.resolving?.value
        #expect(rig.player.current?.id == "x")
        #expect(rig.player.queue.items.map(\.id) == ["a", "x", "b", "c"])
        #expect(rig.music.calls.filter { $0 == "radio a" }.count == 1)
        rig.player.stop()
    }

    @Test func pausingBeforeFirstSoundHoldsDeferredWorkUntilResume() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.ratings["a"] = .like
            $0.lyrics["a"] = Lyrics(lines: ["la"])
            $0.radios["a"] = songs("b")
        }
        _ = await started(rig)
        rig.player.afterStartDelay = .milliseconds(20)
        rig.player.showsLyrics = true
        rig.player.startRadio(from: song("a"))
        rig.player.setPaused(true)
        await rig.settle()
        await rig.player.lyricsLoad?.value
        #expect(!rig.player.isPlaying)
        #expect(rig.player.lyrics == .loaded(Lyrics(lines: ["la"])), "open lyrics still load while paused")
        #expect(!rig.music.calls.contains("radio a"))
        #expect(!rig.music.calls.contains("rating a"))

        rig.player.setPaused(false)
        await rig.settle()
        await rig.player.ratingLoad?.value
        #expect(rig.player.rating == .like)
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"])
        #expect(rig.music.calls.filter { $0 == "radio a" }.count == 1)
        #expect(rig.music.calls.filter { $0 == "rating a" }.count == 1)
        #expect(rig.music.calls.filter { $0 == "lyrics a" }.count == 1)
    }

    @Test func nextTapDoesNotRefetchRadioWhenAutoplayReturnedNothingNew() async {
        let rig = await started()
        rig.music.set { $0.radios["a"] = songs("a") }
        await rig.play(songs("a"))
        await rig.tick(at: 100)
        #expect(rig.music.calls.filter { $0 == "radio a" }.count == 1)
        rig.player.next()
        await rig.settle()
        #expect(rig.music.calls.filter { $0 == "radio a" }.count == 1, "no duplicate radio on Next tap for exhausted seed")
        #expect(!rig.player.isPlaying)
    }

    @Test func lyricsPassDurationAndExistingSource() async {
        let rig = await started()
        let lineSynced = Lyrics(lines: ["la"], starts: [1], source: "Source: YouTube")
        rig.music.set {
            $0.lyrics["a"] = lineSynced
            $0.lyricsSources["a"] = [.youtube: lineSynced]
        }
        // Track without duration (as on Home tiles) inherits stream duration (200s) before lyrics fetch
        rig.player.afterStartDelay = .seconds(5)
        let undated = Track(id: "a", title: "Undated", duration: nil)
        rig.player.showsLyrics = true
        // Resolve then signal first sound directly so `settle()` never waits out the 5 s fallback timer
        rig.player.play([undated])
        await rig.player.resolving?.value
        await rig.soundStarts()
        await rig.player.lyricsLoad?.value
        let call = rig.music.state.withLock(\.lyricsCalls).first
        #expect(call?.id == "a")
        #expect(call?.duration == 200, "stream duration supplied to avoid `/next` length lookup")

        _ = await rig.player.lyricsSources()
        let sourcesCall = rig.music.state.withLock(\.lyricsSourcesCalls).first
        #expect(sourcesCall?.id == "a" && sourcesCall?.existing == lineSynced && sourcesCall?.duration == 200)
    }

    @Test func staleLyricsPrefetchesCancelWhenTrackChangesOrLyricsClose() async {
        let rig = await started()
        rig.music.set { $0.held = ["lyrics b"] }
        rig.player.showsLyrics = true
        await rig.play(songs("a", "b", "c"))
        await rig.yieldToTasks()
        let prefetched = rig.player.lyricsAhead["b"]
        #expect(prefetched != nil)

        rig.player.showsLyrics = false
        #expect(prefetched?.isCancelled == true, "closing lyrics cancels stale prefetch")
        #expect(rig.player.lyricsAhead.isEmpty)
        rig.music.release("lyrics b")
        await rig.settle()
        #expect(rig.player.lyricsCache.peek("b") == nil, "cancelled prefetch does not populate cache")
    }

    @Test func loadLyricsJoinsMatchingInFlightPrefetch() async {
        let rig = await started()
        let lyricsB = Lyrics(lines: ["from prefetch"], starts: [1])
        rig.music.set {
            $0.lyrics["b"] = lyricsB
            $0.held = ["lyrics b"]
        }
        rig.player.showsLyrics = true
        await rig.play(songs("a", "b", "c"))
        await rig.yieldToTasks()
        #expect(rig.player.lyricsAhead["b"] != nil)

        // Skip to b while prefetch is still in flight -> joins it with zero duplicate fetch
        rig.player.next()
        await rig.player.resolving?.value
        if let id = rig.playing?.id { rig.player.handle(.started(id: id)) }
        await rig.yieldToTasks()
        #expect(rig.player.lyricsAhead["b"] == nil, "consumed by loadLyrics")
        #expect(rig.music.calls.filter { $0 == "lyrics b" }.count == 1, "joined in-flight prefetch without duplicate request")
        rig.music.release("lyrics b")
        await rig.player.lyricsLoad?.value
        #expect(rig.player.lyrics == .loaded(lyricsB))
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

        // Smart Shuffle radio task cancels when Smart Shuffle turns off or queue is replaced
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
        rig.player.downloads.index.songs["a"] = DownloadedSong(track: undated, stream: FakeMusic.stream("a"), added: .now)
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
