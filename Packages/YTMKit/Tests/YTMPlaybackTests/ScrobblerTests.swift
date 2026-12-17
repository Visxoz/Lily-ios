import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

struct ScrobblerTests {
    private let ms = Duration.milliseconds

    @Test func countsOnlyTimePlayedThrough() {
        #expect(Scrobbler.playedThrough(moved: 0.25, elapsed: ms(250), speed: 1) == 0.25, "a tick")
        #expect(Scrobbler.playedThrough(moved: 5, elapsed: ms(5000), speed: 1) == 5, "a tick held up by the main actor")
        #expect(Scrobbler.playedThrough(moved: 30, elapsed: ms(250), speed: 1) == 0, "a seek")
        #expect(Scrobbler.playedThrough(moved: -30, elapsed: ms(250), speed: 1) == 0, "back")
        #expect(Scrobbler.playedThrough(moved: 0, elapsed: ms(250), speed: 1) == 0, "paused")
        #expect(Scrobbler.playedThrough(moved: 6.5, elapsed: ms(5000), speed: 1.3) == 6.5, "a held-up tick at a faster speed")
        #expect(Scrobbler.playedThrough(moved: 6.5, elapsed: ms(5000), speed: 1) == 0, "too far for the time at 1x")
    }

    @Test func aPlayCountsAfterItsDelayOrHalfAShortSong() {
        #expect(!Scrobbler.playCounts(heard: 1, length: 200, after: 30), "a skip")
        #expect(!Scrobbler.playCounts(heard: 29, length: 200, after: 30))
        #expect(Scrobbler.playCounts(heard: 30, length: 200, after: 30))
        #expect(Scrobbler.playCounts(heard: 10, length: 20, after: 30), "half a short song")
        #expect(!Scrobbler.playCounts(heard: 0, length: 0, after: 30), "an unknown length")
        #expect(Scrobbler.playCounts(heard: 30, length: 0, after: 30))
        #expect(Scrobbler.playCounts(heard: 10, length: 200, after: 10))
        #expect(!Scrobbler.playCounts(heard: 59, length: 200, after: 60))
        #expect(Scrobbler.playCounts(heard: 45, length: 90, after: 60), "half a song shorter than two delays")
    }

    @Test func aShortSongReachesSpeedDialOnceWithoutAScrobble() {
        var scrobbler = Scrobbler()
        scrobbler.start(song("a"), countsAfter: 30, scrobblePercent: 50)
        var at = ContinuousClock.now
        _ = scrobbler.heard(position: 0, length: 20, speed: 1, at: at)
        at += .milliseconds(250)
        let sought = scrobbler.heard(position: 9, length: 20, speed: 1, at: at)
        #expect(sought.heard == nil, "a seek counts nothing")
        var position = 9.0
        var heard: [String] = []
        var scrobbled = 0
        for _ in 0..<40 {
            at += .milliseconds(250)
            position += 0.25
            let result = scrobbler.heard(position: position, length: 20, speed: 1, at: at)
            if let track = result.heard { heard.append(track.id) }
            if result.scrobble != nil { scrobbled += 1 }
        }
        #expect(heard == ["a"], "10 s heard of 20, once")
        #expect(scrobbled == 0, "too short for Last.fm")
    }

    @Test func countsHalfATrackOrFourMinutes() {
        #expect(!Scrobbler.counts(heard: 20, length: 30, percent: 50), "30 seconds is too short")
        #expect(!Scrobbler.counts(heard: 89, length: 180, percent: 50))
        #expect(Scrobbler.counts(heard: 90, length: 180, percent: 50))
        #expect(Scrobbler.counts(heard: 240, length: 1200, percent: 50), "four minutes of a long one")
        #expect(!Scrobbler.counts(heard: 239, length: 1200, percent: 50))
    }

    @Test func countsTheChosenShareUnderFourMinutes() {
        #expect(!Scrobbler.counts(heard: 44, length: 180, percent: 25))
        #expect(Scrobbler.counts(heard: 45, length: 180, percent: 25))
        #expect(!Scrobbler.counts(heard: 161, length: 180, percent: 90))
        #expect(Scrobbler.counts(heard: 162, length: 180, percent: 90))
        #expect(Scrobbler.counts(heard: 240, length: 1200, percent: 90), "still four minutes of a long one")
        #expect(!Scrobbler.counts(heard: 30, length: 30, percent: 25), "30 seconds is still too short")
    }

    @Test func scrobblesOnceWhatWasHeardCounts() {
        var scrobbler = Scrobbler()
        scrobbler.start(song("a"), countsAfter: 60, scrobblePercent: 50)
        let start = ContinuousClock.now
        let result1 = scrobbler.heard(position: 0, length: 60, speed: 1, at: start)
        #expect(result1.scrobble == nil)
        let result2 = scrobbler.heard(position: 100, length: 60, speed: 1, at: start + .milliseconds(250))
        #expect(result2.scrobble == nil, "a seek counts nothing")
        var at = start + .milliseconds(250)
        var position = 100.0
        var scrobbled: [String] = []
        for _ in 0..<130 {
            at += .milliseconds(250)
            position += 0.25
            if let play = scrobbler.heard(position: position, length: 60, speed: 1, at: at).scrobble { scrobbled.append(play.track.id) }
        }
        #expect(scrobbled == ["a"], "30 s heard of 60, once")
    }

    @Test func aSeekWhilePausedCountsNothing() {
        var scrobbler = Scrobbler()
        scrobbler.start(song("a"), countsAfter: 1, scrobblePercent: 50)
        let start = ContinuousClock.now
        _ = scrobbler.heard(position: 0, length: 200, speed: 1, at: start)
        scrobbler.seeked()
        _ = scrobbler.heard(position: 180, length: 200, speed: 1, at: start + .seconds(600))
        let counted = scrobbler.heard(position: 181, length: 200, speed: 1, at: start + .seconds(601))
        #expect(counted.heard?.id == "a")
        let taken = scrobbler.takeHeard()
        #expect(taken?.seconds == 1, "ten minutes paused and three sought add nothing")
    }

    @Test func replayTakesTheTimeOnceThePlayCounts() {
        var scrobbler = Scrobbler()
        scrobbler.start(song("a"), countsAfter: 2, scrobblePercent: 50)
        let start = ContinuousClock.now
        _ = scrobbler.heard(position: 0, length: 200, speed: 1, at: start)
        _ = scrobbler.heard(position: 1, length: 200, speed: 1, at: start + .seconds(1))
        let early = scrobbler.takeHeard()
        #expect(early == nil, "not counted yet")
        _ = scrobbler.heard(position: 2, length: 200, speed: 1, at: start + .seconds(2))
        let first = scrobbler.takeHeard()
        let again = scrobbler.takeHeard()
        #expect(first?.seconds == 2)
        #expect(again?.seconds == 0, "taken once")
        _ = scrobbler.heard(position: 3, length: 200, speed: 1, at: start + .seconds(3))
        let later = scrobbler.takeHeard()
        #expect(later?.seconds == 1)
    }

    @MainActor
    @Test func likesLoveOnlyWithTheSettingOn() async {
        let rig = await started()
        await rig.play(songs("a", "b"))
        rig.player.rate(.like)
        await rig.settle()
        #expect(await rig.scrobblers[0].loved.isEmpty, "off by default")
        rig.settings.value.lastFMLove = true
        rig.player.rate(.like)
        await rig.settle()
        rig.player.rate(.like)
        await rig.settle()
        rig.player.rate(.none, track: song("c"))
        await rig.settle()
        #expect(await rig.scrobblers[0].loved == ["unlove a", "love a", "unlove c"], "taking a like back unloves, off the player too")
    }

    @MainActor
    @Test func lovesGoOneAtATimeWithEachSongsLatest() async {
        let rig = await started()
        rig.settings.value.lastFMLove = true
        rig.player.recorder.love(song("a"), true)
        rig.player.recorder.love(song("b"), true)
        rig.player.recorder.love(song("a"), false)
        await rig.settle()
        #expect(await rig.scrobblers[0].loved == ["unlove a", "love b"], "a's like taken back before it went")
        #expect(await !rig.scrobblers[0].overlapped, "each waits for the one before")
        rig.player.recorder.love(song("a"), true)
        await rig.settle()
        #expect(await rig.scrobblers[0].loved == ["unlove a", "love b", "love a"], "sends again once idle")
    }

    private func waitForNowPlaying(_ scrobbler: FakeScrobbler, expected: [String]) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await scrobbler.nowPlaying == expected { return }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @MainActor
    @Test func reconnectSendsOnlyTheSongStillPlayingToBothServices() async throws {
        let rig = await started()
        let recorder = rig.player.recorder
        rig.player.downloads.follow(online: false, metered: false)
        await rig.settle()
        for service in rig.scrobblers { #expect(await !service.online) }
        recorder.nowPlayingDelay = .milliseconds(10)
        for track in songs("a", "b", "c") {
            recorder.record(track, reportToYouTube: false, paused: false, onScreen: false)
        }
        try await Task.sleep(for: .milliseconds(30))
        for service in rig.scrobblers { #expect(await service.nowPlaying.isEmpty) }

        // The song already waited out its delay while offline
        recorder.nowPlayingDelay = .seconds(30)
        rig.player.downloads.follow(online: true, metered: false)
        for service in rig.scrobblers {
            try await waitForNowPlaying(service, expected: ["c"])
            #expect(await service.online)
            #expect(await service.nowPlaying == ["c"])
        }
    }

    @MainActor
    @Test func lowDataModeStillAllowsPlaysButWaitsToAnnounceTheCurrentSong() async throws {
        let rig = await started()
        await rig.settle()
        let recorder = rig.player.recorder
        await recorder.followNetwork(online: false, constrained: false)
        await recorder.followNetwork(online: true, constrained: true)
        recorder.record(song("a"), reportToYouTube: false, paused: false, onScreen: false)
        await rig.settle()
        for service in rig.scrobblers {
            #expect(await service.online)
            #expect(await service.nowPlaying.isEmpty)
        }
        await recorder.followNetwork(online: true, constrained: false)
        try await waitForNowPlaying(rig.scrobblers[0], expected: ["a"])
        #expect(await rig.scrobblers[0].nowPlaying == ["a"])
    }

    @MainActor
    @Test func reconnectDuringAPauseWaitsForResumeAndNeverAnnouncesAStoppedSong() async throws {
        let rig = await started()
        await rig.settle()
        let recorder = rig.player.recorder
        await recorder.followNetwork(online: false, constrained: false)
        recorder.record(song("a"), reportToYouTube: false, paused: false, onScreen: false)
        recorder.pauseNowPlaying()
        await recorder.followNetwork(online: true, constrained: false)
        await rig.settle()
        #expect(await rig.scrobblers[0].nowPlaying.isEmpty)
        recorder.resumeNowPlaying()
        try await waitForNowPlaying(rig.scrobblers[0], expected: ["a"])
        await recorder.followNetwork(online: false, constrained: false)
        recorder.record(song("b"), reportToYouTube: false, paused: false, onScreen: false)
        recorder.cancelNowPlaying()
        await recorder.followNetwork(online: true, constrained: false)
        await rig.settle()
        #expect(await rig.scrobblers[0].nowPlaying == ["a"])
    }

    @MainActor
    @Test func nowPlayingScrobbleUpdatesDebounceAndCancelOnSkip() async throws {
        let rig = await started()
        rig.player.recorder.nowPlayingDelay = .seconds(30)
        await rig.play(songs("a", "b", "c"))
        #expect(await rig.scrobblers[0].nowPlaying.isEmpty, "debounced before settle delay")

        // Skip rapidly before the debounce expires
        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        #expect(await rig.scrobblers[0].nowPlaying.isEmpty, "skipping cancels track a and debounces track b")

        // Skip to c with a short settle delay and wait for it to send
        rig.player.recorder.nowPlayingDelay = .milliseconds(20)
        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        try await waitForNowPlaying(rig.scrobblers[0], expected: ["c"])
        #expect(await rig.scrobblers[0].nowPlaying == ["c"], "skipped tracks never sent nowPlaying")
    }

    @MainActor
    @Test func pausingWithinNowPlayingDelayRetainsTrackAndSendsOnResume() async throws {
        let rig = await started()
        rig.player.recorder.nowPlayingDelay = .seconds(30)
        await rig.play(songs("a", "b"))
        #expect(await rig.scrobblers[0].nowPlaying.isEmpty)

        // Pause before delay expires, timer cancels and nothing sends while paused
        rig.player.setPaused(true)
        rig.player.recorder.nowPlayingDelay = .milliseconds(20)
        try await Task.sleep(for: .milliseconds(40))
        await rig.yieldToTasks()
        #expect(await rig.scrobblers[0].nowPlaying.isEmpty, "never sends while paused")

        // Resume re-arms the timer and sends once after the delay
        rig.player.setPaused(false)
        try await waitForNowPlaying(rig.scrobblers[0], expected: ["a"])
        #expect(await rig.scrobblers[0].nowPlaying == ["a"], "resuming sends the deferred nowPlaying update")

        // Pausing and resuming again after it already sent sends nothing extra
        rig.player.setPaused(true)
        rig.player.setPaused(false)
        try await Task.sleep(for: .milliseconds(40))
        await rig.yieldToTasks()
        #expect(await rig.scrobblers[0].nowPlaying == ["a"], "sent at most once per play")
    }

    @MainActor
    @Test func restartingThePlayWithinNowPlayingDelaySendsItOnceWithoutASecondPlay() async throws {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        _ = await started(rig)
        rig.player.recorder.nowPlayingDelay = .seconds(30)
        await rig.play(songs("a", "b"))
        #expect(await rig.scrobblers[0].nowPlaying.isEmpty)

        // Reloaded as after a media services reset, inside the debounce
        rig.player.recorder.nowPlayingDelay = .milliseconds(20)
        rig.player.restartCurrent()
        await rig.settle()
        await rig.soundStarts()
        try await waitForNowPlaying(rig.scrobblers[0], expected: ["a"])
        try await Task.sleep(for: .milliseconds(40))
        await rig.yieldToTasks()
        #expect(await rig.scrobblers[0].nowPlaying == ["a"], "sent once for the play")
        #expect(rig.music.calls.filter { $0 == "report a" }.count == 1, "the restart is not a second play")
    }
}
