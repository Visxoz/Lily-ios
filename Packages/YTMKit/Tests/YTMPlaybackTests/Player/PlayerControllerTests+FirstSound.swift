import Foundation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

extension PlayerControllerTests {
    /// Starts the radio of a, a liked song, with lyrics open and `delay` to wait for its first sound
    private func radioStarted(bringing tracks: [Track], afterStartDelay delay: Duration) async -> Rig {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.ratings["a"] = .like
            $0.lyrics["a"] = Lyrics(lines: ["la"])
            $0.radios["a"] = tracks
        }
        _ = await started(rig)
        rig.player.afterStartDelay = delay
        rig.player.showsLyrics = true
        rig.player.startRadio(from: song("a"))
        return rig
    }

    @Test func defersRadioRatingAndLyricsUntilFirstSound() async {
        let rig = await radioStarted(bringing: songs("b", "c"), afterStartDelay: .seconds(10))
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
        let rig = await radioStarted(bringing: songs("b"), afterStartDelay: .milliseconds(20))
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
        let rig = await radioStarted(bringing: songs("b"), afterStartDelay: .milliseconds(20))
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

    @Test(arguments: [true, false]) func staleLyricsPrefetchesCancelWhenTrackChangesOrLyricsClose(trackChanges: Bool) async {
        let rig = await started()
        rig.music.set { $0.held = ["lyrics b"] }
        rig.player.showsLyrics = true
        await rig.play(songs("a", "b", "c"))
        await rig.yieldToTasks()
        let prefetched = rig.player.lyricsAhead["b"]
        #expect(prefetched != nil)

        if trackChanges { rig.player.jump(to: 2) } else { rig.player.showsLyrics = false }
        #expect(prefetched?.task.isCancelled == true, "jumping past b or closing lyrics cancels its prefetch at once")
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

        rig.player.next()
        await rig.player.resolving?.value
        await rig.soundStartsUnsettled()
        #expect(rig.player.lyricsAhead["b"] == nil, "consumed by loadLyrics")
        #expect(rig.music.calls.filter { $0 == "lyrics b" }.count == 1, "joined in-flight prefetch without duplicate request")
        rig.music.release("lyrics b")
        await rig.player.lyricsLoad?.value
        #expect(rig.player.lyrics == .loaded(lyricsB))
    }
}
