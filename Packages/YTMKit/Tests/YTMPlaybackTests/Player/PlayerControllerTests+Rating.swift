import Foundation
import Observation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

extension PlayerControllerTests {
    /// Launched signed in, with `change` made first
    func signedIn(_ change: @Sendable (inout FakeMusic.State) -> Void = { _ in }) async -> Rig {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            change(&$0)
        }
        await rig.player.start()
        return rig
    }

    @Test func ratingTogglesAndADislikeSkips() async {
        let rig = await signedIn()
        rig.player.play(songs("a", "b"))
        await rig.settle()
        rig.player.rate(.like)
        #expect(rig.player.rating == .like)
        rig.player.rate(.like)
        #expect(rig.player.rating == .none, "liked again takes it back")
        rig.player.rate(.dislike)
        await rig.settle()
        #expect(rig.player.current?.id == "b")
        #expect(rig.music.calls.filter { $0.hasPrefix("rate ") } == ["rate a LIKE", "rate a INDIFFERENT", "rate a DISLIKE"], "in tap order")
    }

    @Test func ratingsMadeOfflineAreSentOnceOnlineForTheirAccountAlone() async {
        let offline = await signedIn { $0.unreachable = true }
        offline.player.rate(.like, track: song("a"))
        offline.player.rate(.like, track: song("b"))
        offline.player.rate(.like, track: song("b"))
        await offline.player.ratingsSettled()
        #expect(offline.settings.rating(of: song("a")) == .like, "kept, not put back")

        let other = Rig(store: offline.store)
        other.music.set { $0.signedIn = true; $0.account = "b" }
        await other.player.start()
        await other.player.ratingsSettled()
        #expect(!other.music.calls.contains { $0.hasPrefix("rate ") })
        #expect(other.settings.rating(of: song("a")) == Rating.none)

        let back = Rig(store: offline.store)
        back.music.set { $0.signedIn = true; $0.unreachable = true }
        await back.player.start()
        #expect(back.settings.rating(of: song("a")) == .like, "still shown after a relaunch")
        back.player.rate(.dislike, track: song("b"))
        await back.settle()
        await back.player.ratingsSettled()
        back.music.set { $0.unreachable = false }
        back.player.rate(.like, track: song("c"))
        await back.player.ratingsSettled()
        await back.player.ratingsSettled()
        #expect(
            back.music.calls.filter { $0.hasPrefix("rate ") } == ["rate c LIKE", "rate a LIKE", "rate b DISLIKE"],
            "the next one that gets through sends those kept, each song's newest alone"
        )
        #expect(back.player.keptRatings.isEmpty)
    }

    @Test func aRatingOvertakenByAnAccountSwitchWaitsForItsOwn() async {
        let rig = await signedIn()
        rig.player.rate(.like, track: song("a"))
        rig.music.set { $0.account = "b" }
        await rig.player.accountDidChange()
        await rig.player.ratingsSettled()
        #expect(!rig.music.calls.contains { $0.hasPrefix("rate ") }, "never sent as the other account")
        rig.music.set { $0.account = "a" }
        await rig.player.accountDidChange()
        await rig.player.ratingsSettled()
        #expect(rig.music.calls.filter { $0.hasPrefix("rate ") } == ["rate a LIKE"])
        #expect(rig.player.keptRatings.isEmpty)
    }

    @Test func aRatingAnsweredAfterASwitchLeavesTheOtherLibraryAlone() async {
        let rig = await signedIn()
        let revision = rig.player.libraryRevision
        rig.player.rated(song("a"), .like, by: "b")
        #expect(rig.player.libraryRevision == revision)
        rig.player.rated(song("a"), .like, by: rig.player.account)
        #expect(rig.player.libraryRevision == revision + 1)
    }

    @Test func likingASongNotPlayingThatItsRowShowsLikedTakesItBack() async {
        let rig = await signedIn()
        rig.player.play(songs("a"))
        await rig.settle()
        var liked = song("b")
        liked.rating = .like
        rig.player.rate(.like, track: liked)
        #expect(rig.settings.rating(of: liked) == Rating.none, "this session's rating beats the row's")
        rig.player.rate(.dislike, track: liked)
        #expect(rig.settings.rating(of: liked) == .dislike)
        await rig.settle()
        #expect(rig.music.calls.filter { $0.hasPrefix("rate ") } == ["rate b INDIFFERENT", "rate b DISLIKE"])
        #expect(rig.player.current?.id == "a", "only the playing song is skipped")
    }

    @Test(arguments: [true, false]) func dislikingAQueuedSongLeavesItOutOnlyWhenSkipping(skip: Bool) async {
        let rig = await signedIn()
        rig.settings.value.skipDisliked = skip
        rig.player.apply(rig.settings.value)
        rig.player.play(songs("a", "b", "c"))
        await rig.settle()
        rig.player.rate(.dislike, track: song("b"))
        #expect(rig.player.queue.items.map(\.id) == (skip ? ["a", "c"] : ["a", "b", "c"]))
        #expect(rig.player.current?.id == "a")
    }

    @Test func turningOnSkipDislikedLeavesOutQueuedDislikesButNotThePlayingSong() async {
        let rig = await signedIn()
        rig.settings.value.skipDisliked = false
        rig.player.apply(rig.settings.value)
        var listed = song("b")
        listed.rating = .dislike
        var undone = song("d")
        undone.rating = .dislike
        rig.player.play([song("a"), listed, song("c"), undone])
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "c", "d"], "nothing left out while off")
        rig.settings.setRating(.dislike, for: "a")
        rig.settings.setRating(.dislike, for: "c")
        rig.settings.setRating(.none, for: "d")
        rig.settings.value.skipDisliked = true
        rig.player.apply(rig.settings.value)
        #expect(rig.player.queue.items.map(\.id) == ["a", "d"])
        #expect(rig.player.current?.id == "a")
    }

    @Test func aDislikeFoundAsASongPlaysSkipsItUnlessPickedByHand() async {
        let rig = await signedIn {
            $0.ratings["a"] = .dislike
            $0.ratings["b"] = .dislike
        }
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
        let rig = await signedIn { $0.ratings["a"] = .dislike }
        rig.settings.value.skipDisliked = true
        await rig.play(songs("a", "b"), startAt: tapped ? 0 : nil)
        await rig.player.ratingLoad?.value
        await rig.settle()
        #expect(rig.player.current?.id == (tapped ? "a" : "b"), "the Play button picks nothing by hand")
    }

    /// Liked, then unliked behind the app's Undo, which sends nothing yet
    private func heldUnlike() async -> Rig {
        let rig = await signedIn()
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
        rig.player.loadRating()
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
        let rig = await signedIn { $0.radios["a"] = songs("x", "y") }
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
        let rig = await signedIn {
            $0.radios["a"] = songs("x", "y")
            $0.held = ["radio a"]
        }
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
        let rig = await signedIn {
            // Else Smart Shuffle seeding from `a` brings only songs already queued
            $0.firstRadios["a"] = (0..<12).map { song("x\($0)") }
            $0.anyRadio = (0..<12).map { song("r\($0)") }
        }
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
        let rig = await signedIn { $0.radios["a"] = songs("x", "y") }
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
        let rig = await signedIn { $0.radios["a"] = songs("x", "y") }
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
        let rig = await signedIn {
            $0.radios["a"] = songs("x", "y")
            $0.held = ["radio a"]
            change(&$0)
        }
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
        let rig = await signedIn { $0.radios["a"] = songs("x", "y") }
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
        let rig = await signedIn {
            $0.radios["a"] = songs("x", "y")
            $0.held = ["radio a"]
        }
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
}
