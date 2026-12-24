import Foundation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct PlayerSettingsTests {
    @Test func automixQueuesTheNextSongByItsReachInPlaceOfTheCrossfade() async throws {
        let rig = await started()
        rig.settings.value.crossfade = true
        rig.settings.value.automix = true
        rig.player.apply(rig.settings.value)
        await rig.play([song("a", album: "x", number: 1), song("b", album: "y", number: 1)])
        await rig.tick(at: 110)
        #expect(rig.audio.next == nil, "not yet")
        await rig.tick(at: 112)
        #expect(rig.audio.next?.id.hasPrefix("b#") == true, "queued by the longest blend, the silence it may cut and the models' time")
        #expect(rig.audio.nextTransition == .automix)
    }

    @Test func changingAccountTakesTheOldOnesRatingsOffTheQueue() async {
        let rig = await started()
        rig.settings.value.skipDisliked = false
        rig.player.apply(rig.settings.value)
        var tracks = songs("a", "b", "c")
        tracks[0].rating = .like
        tracks[2].rating = .dislike
        await rig.play(tracks)
        await rig.player.accountDidChange()
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "c"])
        #expect(rig.player.queue.items.allSatisfy { $0.rating == .none })
        #expect(rig.player.current?.id == "a" && rig.player.current?.rating == Rating.none)
    }

    /// Plays two songs to 30 s from the first's end, by which Automix has queued the second, though a crossfade hasn't.
    private func automixed(_ rig: Rig, automix: Bool = true) async {
        await playing(rig, [song("a", album: "x", number: 1), song("b", album: "y", number: 1)], automix: automix)
        await rig.tick(at: 170)
    }

    /// Plays `tracks` to the first's first sound, with Automix on or else a crossfade.
    private func playing(_ rig: Rig, _ tracks: [Track], automix: Bool = true) async {
        rig.settings.value.automix = automix
        rig.settings.value.crossfade = !automix
        rig.player.apply(rig.settings.value)
        await rig.play(tracks)
        await rig.settle()
    }

    /// The songs asked where they are sung, in order of ID.
    private func sungAsked(_ rig: Rig) -> [String] {
        rig.music.calls.filter { $0.hasPrefix("sung") }.sorted()
    }

    @Test func automixIsToldWhereBothSongsAreSung() async throws {
        let rig = await started()
        rig.music.set { $0.sung = ["a": [10..<20], "b": [1..<5]] }
        await automixed(rig)
        #expect(rig.audio.nextSung == Sung(current: [10..<20], next: [1..<5]))
        #expect(sungAsked(rig) == ["sung a", "sung b"], "each asked once")
    }

    @Test func theLyricsShownStandInForAskingWhereSongsAreSung() async throws {
        let rig = await started()
        rig.player.showsLyrics = true
        rig.music.set {
            $0.lyrics["a"] = Lyrics(lines: ["la"], starts: [10])
            $0.sung["b"] = [1..<5]
        }
        await automixed(rig)
        #expect(rig.audio.nextSung == Sung(current: [10..<15]), "a song without lyrics isn't asked")
        #expect(sungAsked(rig).isEmpty)
    }

    @Test func theLyricsShownWinOverYouTubesOnceTheyLand() async throws {
        let rig = await started()
        rig.music.set {
            $0.lyrics["a"] = Lyrics(lines: ["la"], starts: [10])
            $0.sung["a"] = [1..<2]
        }
        await playing(rig, [song("a", album: "x", number: 1), song("b", album: "y", number: 1)])
        #expect(rig.music.calls.contains("sung a"), "YouTube's first")
        rig.player.showsLyrics = true
        await rig.player.lyricsLoad?.value
        await rig.tick(at: 170)
        #expect(rig.audio.nextSung.current == [10..<15])
    }

    @Test(arguments: [nil, .youtube, .kugou] as [LyricsSource?])
    func youTubesGuessMovesWithTheTimingSetUnlessForAnotherSource(source: LyricsSource?) async throws {
        let rig = await started()
        rig.music.set { $0.sung = ["a": [10..<20], "b": [1..<5]] }
        await playing(rig, [song("a", album: "x", number: 1), song("b", album: "y", number: 1)])
        // Once found, so a nudge since counts
        rig.player.lyricsPicks["a"] = LyricsPick(source: source, tenths: 15)
        rig.player.lyricsPicks["b"] = LyricsPick(source: source, tenths: -5)
        await rig.tick(at: 170)
        let moved = Sung(current: [11.5..<21.5], next: [0.5..<4.5])
        #expect(rig.audio.nextSung == (source == .kugou ? Sung(current: [10..<20], next: [1..<5]) : moved))
    }

    @Test func theLyricsShownMoveWithTheTimingSetForTheirSource() async throws {
        let rig = await started()
        rig.player.showsLyrics = true
        rig.player.lyricsPicks["a"] = LyricsPick(source: .kugou, tenths: -5)
        rig.music.set { $0.lyricsSources["a"] = [.kugou: Lyrics(lines: ["la"], starts: [10])] }
        await automixed(rig)
        #expect(rig.audio.nextSung.current == [9.5..<14.5])
    }

    @Test(arguments: [(Lyrics(lines: ["la"], starts: [1]), false), (nil, false), (nil, true)] as [(Lyrics?, Bool)])
    func aDownloadedSongIsFoundWhereItIsSungByItsSavedLyrics(kept: Lyrics?, lost: Bool) async throws {
        let rig = await started()
        let saved = rig.player.downloads.lyrics
        saved.save(kept, for: "b")
        if lost {
            // Once written
            _ = await saved.read("b")
            try FileManager.default.removeItem(at: rig.store.downloads.appending(path: "Lyrics/b"))
        }
        rig.player.lyricsPicks["b"] = LyricsPick(source: .kugou, tenths: 5)
        rig.music.set { $0.sung = ["a": [10..<20], "b": [100..<200]] }
        await playing(rig, [song("a", album: "x", number: 1), song("b", album: "y", number: 1)])
        // Queued behind the lookup's read
        _ = await saved.read("b")
        await rig.tick(at: 170)
        // A lost file asks YouTube, whose guess isn't moved for another source
        let next: [Range<Double>]? = lost ? [100..<200] : kept == nil ? nil : [1.5..<6.5]
        #expect(rig.audio.nextSung == Sung(current: [10..<20], next: next), "saved lyrics moved as picked, none kept as none")
        #expect(sungAsked(rig) == (lost ? ["sung a", "sung b"] : ["sung a"]), "offline unless the file is lost")
    }

    @Test func noOneIsAskedWhereSongsAreSungUnlessAutomixWillPlayTheNext() async throws {
        for endOfSong in [false, true] {
            let rig = await started()
            rig.music.set { $0.sung = ["a": [10..<20], "b": [1..<5]] }
            if endOfSong { rig.player.setSleepTimer(.endOfSong) }
            await automixed(rig, automix: endOfSong)
            #expect(sungAsked(rig).isEmpty, "end of song: \(endOfSong)")
        }
    }

    @Test func turningAutomixOffStopsTheLookupsOfWhereSongsAreSung() async throws {
        let rig = await started()
        rig.music.set { $0.held = ["sung a", "sung b"] }
        await automixed(rig)
        for automix in [false, true] {
            rig.settings.value.automix = automix
            rig.player.apply(rig.settings.value)
        }
        await rig.settle()
        for id in ["a", "b"] {
            #expect(rig.music.calls.filter { $0 == "sung \(id)" }.count == 2, "asked afresh")
            rig.music.release("sung \(id)")
        }
        await rig.settle()
        #expect(rig.music.calls.filter { $0.hasPrefix("cancelled") }.sorted() == ["cancelled sung a", "cancelled sung b"])
    }

    @Test func aSongThatLeavesTheCurrentAndNextIsNoLongerAsked() async throws {
        let rig = await started()
        rig.music.set { $0.held = ["sung a"] }
        await playing(rig, [song("a", album: "x", number: 1), song("b", album: "y", number: 1), song("c", album: "z", number: 1)])
        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        rig.music.release("sung a")
        await rig.settle()
        #expect(rig.music.calls.contains("cancelled sung a"))
    }

    @Test(arguments: [(song("s"), false), (song("s"), true), (nil, false)])
    func aVideoNextIsAskedWhereItIsSungOnlyOnceItWontBeSwapped(version: Track?, fails: Bool) async throws {
        let rig = await started()
        rig.music.set {
            $0.songVersions["v"] = version
            $0.held = ["s"]
            if fails { $0.failing = ["s"] }
        }
        await playing(rig, [song("a", album: "x", number: 1), song("v", video: true)])
        // Asked again while the song version's stream resolves, which may yet fail.
        rig.player.prefetchSung()
        if version != nil { #expect(sungAsked(rig) == ["sung a"], "waits for the swap") }
        rig.music.release("s")
        await rig.settle()
        #expect(sungAsked(rig) == ["sung a", version == nil || fails ? "sung v" : "sung s"])
    }

    @Test func aVideoNextWhoseSongVersionIsDownloadedPlaysTheDownloadInItsPlace() async throws {
        let rig = await started()
        rig.music.set {
            $0.songVersions["v"] = song("s")
            $0.held = ["v"]
        }
        rig.player.downloads.index.singles = [song("s")]
        rig.player.downloads.index.songs = ["s": DownloadedSong(track: song("s"), stream: FakeMusic.stream("s"), added: .now)]
        await playing(rig, [song("a", album: "x", number: 1), song("v", video: true), song("w", video: true)])
        #expect(sungAsked(rig) == ["sung a", "sung s"], "swapped at once, as nothing resolves")
        #expect(!rig.player.prefetcher.isPending("v"), "the video's own resolve is dropped")
        rig.music.release("v")
        await rig.settle()
        #expect(!rig.player.prefetcher.has("v"))
        rig.player.next()
        await rig.soundStarts()
        #expect(rig.player.current?.id == "s" && rig.playing.map { rig.player.downloads.holds($0.url) } == true)
        rig.player.next()
        await rig.settle()
        #expect(rig.player.current?.id == "w" && rig.playing?.url.isFileURL == false, "a video without a song version streams")
    }

    @Test func aVideoNextWhoseSongVersionsStreamIsDroppedIsAskedWhereItIsSung() async throws {
        let rig = await started()
        rig.music.set {
            $0.songVersions["v"] = song("s")
            $0.held = ["s"]
        }
        await playing(rig, [song("a", album: "x", number: 1), song("v", video: true)])
        rig.settings.value.quality = .low
        rig.player.apply(rig.settings.value)
        rig.music.release("s")
        await rig.settle()
        #expect(sungAsked(rig) == ["sung a", "sung v"])
    }

    @Test func aNewCrossfadeLengthQueuesTheNextSongAgain() async throws {
        let rig = await started()
        rig.settings.value.crossfade = true
        rig.player.apply(rig.settings.value)
        await rig.play([song("a", album: "x", number: 1), song("b", album: "y", number: 1)])
        await rig.tick(at: 176)
        #expect(rig.audio.next?.id.hasPrefix("b#") == true)

        rig.settings.value.crossfadeSeconds = 3
        rig.player.apply(rig.settings.value)
        #expect(rig.audio.next == nil, "queued with the old length, so dropped")
        await rig.tick(at: 186)
        #expect(rig.audio.next?.id.hasPrefix("b#") == true)
        #expect(rig.audio.nextTransition == .crossfade(3, .equalPower))

        rig.settings.value.crossfadeCurve = .smooth
        rig.player.apply(rig.settings.value)
        #expect(rig.audio.next == nil, "queued with the old curve, so dropped")
        await rig.tick(at: 187)
        #expect(rig.audio.nextTransition == .crossfade(3, .smooth))
    }

    @Test func unpluggingTheDevicePlayingPauses() async throws {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        await rig.play(songs("a", "b"))
        rig.player.outputUnplugged()
        #expect(!rig.player.isPlaying)
        #expect(rig.audio.log.last == "pause")
        #expect(rig.player.current?.id == "a", "the queue and the song stay")
        #expect(await toasts.next() == "Paused, as the device playing was unplugged")
    }

    @Test func unpluggingPlaysOnWithTheSettingOffAndLeavesAPauseAlone() async throws {
        let rig = await started()
        rig.settings.value.pauseOnUnplug = false
        await rig.play(songs("a"))
        rig.player.outputUnplugged()
        #expect(rig.player.isPlaying)
        #expect(!rig.audio.log.contains("pause"))
        #expect(!rig.audio.pauseOnUnplug, "nor does the engine pause itself")

        rig.settings.value.pauseOnUnplug = true
        rig.player.setPaused(true)
        rig.player.outputUnplugged()
        #expect(rig.audio.log.filter { $0 == "pause" }.count == 1, "already paused, so nothing more")
    }

    @Test func theCacheCapFollowsTheSettings() async throws {
        let rig = await started()
        #expect(rig.audio.cacheLimitBytes == Settings().audioCacheBytes, "set once the settings are read")
        rig.settings.value.audioCacheBytes = 1_000_000_000
        rig.player.apply(rig.settings.value)
        #expect(rig.audio.cacheLimitBytes == 1_000_000_000)
    }

    @Test func prefetchSungHonoursLowDataModeLowPowerPauseAndDelayWhileKeepingLocalReads() async throws {
        let rig = await started()
        rig.settings.value.automix = true
        rig.player.apply(rig.settings.value)
        rig.music.set { $0.sung = ["a": [10..<20], "b": [1..<5]] }
        // Save b's lyrics on disk so local reads work offline and in Low Data Mode
        rig.player.downloads.lyrics.save(Lyrics(lines: ["hi"], starts: [2]), for: "b")
        _ = await rig.player.downloads.lyrics.read("b")

        // Low Data Mode: local lyrics for b still populate, network music.sung for a does not fire
        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        await rig.play([song("a", album: "x", number: 1), song("b", album: "y", number: 1)])
        var currentMissedLocally: Bool {
            let sung = rig.player.gapless.sung
            return sung.isLocalChecked("a") && !sung.isAsked("a")
        }
        try await waitFor { currentMissedLocally && rig.player.sung(for: .automix, next: "b").next != nil }
        #expect(sungAsked(rig).isEmpty, "network music.sung gated in Low Data Mode")
        #expect(rig.player.sung(for: .automix, next: "b").next == [2..<7], "local download lyrics still feed Automix in LDM")

        // Turning LDM off lets a fetch from YouTube, without re-asking b
        rig.player.downloads.follow(online: true, metered: false, constrained: false)
        try await waitFor { !sungAsked(rig).isEmpty }
        await rig.settle()
        #expect(sungAsked(rig) == ["sung a"], "resumes network sung fallback once LDM clears")

        // Delay + unresolved swappable video gate next's network music.sung
        let delayed = await started()
        delayed.settings.value.automix = true
        delayed.player.apply(delayed.settings.value)
        delayed.player.prefetchDelay = .seconds(30)
        delayed.music.set {
            $0.sung = ["a": [10..<20], "v": [1..<5], "s": [2..<6]]
            $0.songVersions["v"] = song("s")
        }
        delayed.player.play([song("a", album: "x", number: 1), song("v", album: "y", number: 1, video: true)])
        await delayed.player.resolving?.value
        if let id = delayed.playing?.id { delayed.player.handle(.started(id: id)) }
        try await waitFor { !sungAsked(delayed).isEmpty }
        #expect(sungAsked(delayed) == ["sung a"], "next skips network music.sung during prefetchDelay and before swap")

        // Once prefetch runs, video swaps to song version s and asks sung s (never sung v)
        delayed.player.setPaused(true)
        delayed.player.prefetchDelay = .zero
        delayed.player.setPaused(false)
        await delayed.settle()
        try await waitFor { sungAsked(delayed).contains("sung s") }
        #expect(sungAsked(delayed) == ["sung a", "sung s"], "swapped song asked, video never asked")
    }

    @Test func shuffleAndRepeatSetStraightToAModeAsCyclingWould() async throws {
        let rig = await started()
        rig.music.set { $0.anyRadio = (0..<12).map { song("r\($0)") } }
        let own = (0..<20).map { song("\($0)") }
        rig.player.play(own)
        await rig.settle()
        rig.player.setShuffle(.smart)
        await rig.settle()
        #expect(rig.settings.value.shuffle == .smart)
        #expect(rig.player.queue.current?.id == "0" && !rig.player.queue.recommendedIndices.isEmpty, "shuffled with recommendations")
        rig.player.setShuffle(.on)
        #expect(rig.player.queue.recommendedIndices.isEmpty, "recommendations taken out, still shuffled")
        rig.player.setShuffle(.off)
        #expect(rig.player.queue.items.map(\.id) == own.map(\.id), "the order restored")
        rig.player.setRepeat(.one)
        #expect(rig.settings.value.repeatMode == .one && rig.player.applied?.repeatMode == .one)
        rig.player.setRepeat(.off)
        #expect(rig.player.applied?.repeatMode == .off)
    }

    @Test func shuffleAndRepeatMapToTheSystemsModes() {
        #expect(NowPlayingCenter.shuffleType(.off) == .off)
        #expect(NowPlayingCenter.shuffleType(.on) == .items)
        #expect(NowPlayingCenter.shuffleType(.smart) == .items, "the system has no Smart Shuffle")
        #expect(NowPlayingCenter.shuffleMode(.items, from: .smart) == .smart, "kept, as Smart Shuffle is shuffling")
        #expect(NowPlayingCenter.shuffleMode(.collections, from: .smart) == .smart)
        #expect(NowPlayingCenter.shuffleMode(.items, from: .off) == .on)
        #expect(NowPlayingCenter.shuffleMode(.collections, from: .off) == .on)
        #expect(NowPlayingCenter.shuffleMode(.items, from: .on) == .on)
        #expect(NowPlayingCenter.shuffleMode(.off, from: .smart) == .off)
        for mode in RepeatMode.allCases {
            #expect(NowPlayingCenter.repeatMode(NowPlayingCenter.repeatType(mode)) == mode)
        }
        #expect(NowPlayingCenter.repeatType(.one) == .one && NowPlayingCenter.repeatType(.all) == .all)
    }

    @Test func theSystemsLikeAndDislikeRateOnlyWhenTheRatingMustChange() {
        #expect(NowPlayingCenter.rates(current: .none, asked: .like, negative: false))
        #expect(!NowPlayingCenter.rates(current: .like, asked: .like, negative: false), "already liked")
        #expect(NowPlayingCenter.rates(current: .like, asked: .like, negative: true), "rated again to clear it")
        #expect(!NowPlayingCenter.rates(current: .none, asked: .like, negative: true), "nothing to clear")
        #expect(NowPlayingCenter.rates(current: .like, asked: .dislike, negative: false))
    }

    private func waitFor(_ ready: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for the player", sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}
