import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct StorySoundtrackTests {
    private func addLocalFile(_ id: String, to rig: Rig) async throws {
        let source = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flac")
        try Data("fLaC".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let tags = FileTags(title: "Song \(id)", artist: "Artist", album: nil, seconds: 200, bytes: 4, gain: nil, format: kAudioFormatFLAC)
        await rig.player.files.add([PickedAudio(url: source, tags: tags, song: song(id))])
    }

    private func begin(_ tracks: [YTMCore.Track], in rig: Rig) async -> Bool {
        let ok = rig.player.beginStorySoundtrack(tracks)
        await rig.settle()
        await rig.soundStarts()
        return ok
    }

    @Test func startsTopSongFromEmptyQueueAndClearsNowPlayingOnEnd() async {
        let rig = await started()
        let center = NowPlayingCenter(player: rig.player, motionLoader: MotionArtwork.shared, supportedShapes: [], publishToSystem: false)
        rig.player.nowPlaying = center

        #expect(await begin(songs("top1", "top2"), in: rig))
        #expect(rig.player.hasStorySoundtrack && rig.player.isPlayingStorySoundtrack && rig.player.isStorySoundtrackAudible)
        #expect(rig.player.current?.id == "top1" && rig.player.isPlaying)
        #expect(rig.player.queue.entries.map(\.item.id) == ["top1", "top2"])
        #expect(center.trackID == "top1")

        rig.player.endStorySoundtrack()
        await rig.settle()
        #expect(rig.player.current == nil && !rig.player.isPlaying && rig.player.queue.isEmpty)
        #expect(!rig.player.hasStorySoundtrack && !rig.player.isPlayingStorySoundtrack && !rig.player.isStorySoundtrackAudible)
        #expect(center.trackID == nil && center.metadata.isEmpty && center.published == nil && rig.player.motionClip == nil)
    }

    @Test func isolatesHistoryReplayScrobblingAndAvoidsDoubleRecordOnRestore() async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        _ = await started(rig)
        rig.settings.value.youtubeHistory = true
        await rig.play(songs("prev1", "prev2", "prev3"))
        rig.tick(through: 0...42)

        #expect(rig.music.calls.filter { $0 == "report prev1" }.count == 1)
        #expect(await begin(songs("top1", "top2"), in: rig))

        // Outgoing song's heard time was flushed once, and soundtrack tracks record nothing
        #expect(rig.player.replay.stats.months.first?.songs["prev1"] == ReplayStats.Tally(plays: 1, seconds: 42))
        rig.tick(through: 0...150)
        rig.player.handle(.finished)
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.current?.id == "top2")
        rig.tick(through: 0...40)

        #expect(rig.player.replay.stats.months.first?.songs["top1"] == nil)
        #expect(rig.player.replay.stats.months.first?.songs["top2"] == nil)
        #expect(!rig.history.history.tracks.contains { $0.id == "top1" || $0.id == "top2" })
        #expect(!rig.music.calls.contains("report top1") && !rig.music.calls.contains("report top2"))
        #expect(!rig.player.heard.contains("top1") && !rig.player.heard.contains("top2"))

        rig.player.endStorySoundtrack()
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.current?.id == "prev1" && rig.player.isPlaying)
        #expect(rig.player.queue.entries.map(\.item.id) == ["prev1", "prev2", "prev3"])
        #expect(rig.audio.played.last?.from == 42)
        #expect(rig.music.calls.filter { $0 == "report prev1" }.count == 1)
        #expect(rig.history.history.tracks.filter { $0.id == "prev1" }.count == 1)

        // Continuing playback adds only the newly heard seconds without a second play count
        rig.tick(through: 43...52)
        rig.player.setPaused(true)
        #expect(rig.player.replay.stats.months.first?.songs["prev1"] == ReplayStats.Tally(plays: 1, seconds: 52))
    }

    @Test func restoresPausedQueueAndPreservesHeldPositionWithoutDoubleRecording() async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        _ = await started(rig)
        rig.settings.value.youtubeHistory = true
        await rig.play(songs("prev1", "prev2"))
        rig.tick(through: 0...18)
        rig.player.setPaused(true)
        await rig.settle()

        #expect(await begin(songs("top1"), in: rig))
        #expect(rig.player.current?.id == "top1" && rig.player.isPlaying)

        rig.player.endStorySoundtrack()
        await rig.settle()
        #expect(rig.player.current?.id == "prev1" && !rig.player.isPlaying && rig.player.sessionPosition == 18)

        // Resuming the restored paused song still carries its original play
        rig.player.setPaused(false)
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.music.calls.filter { $0 == "report prev1" }.count == 1)

        // Stopped track with no resume tuple keeps its heldPosition across Replay
        rig.audio.currentTime = 25
        rig.player.stop()
        #expect(rig.player.sessionPosition == 0 && rig.player.playback.heldPosition == 25)
        #expect(rig.player.beginStorySoundtrack(songs("top1")))
        await rig.settle()
        rig.player.endStorySoundtrack()
        await rig.settle()
        #expect(rig.player.playback.heldPosition == 25)
    }

    @Test func adoptsPlayingLeadTrackAndTogglesMuteWithoutPausing() async {
        let rig = await started().play(songs("top1", "other"))
        let presentationsBefore = rig.player.presentations

        #expect(rig.player.beginStorySoundtrack(songs("top1", "top2")))
        await rig.settle()
        #expect(rig.player.hasStorySoundtrack && !rig.player.isPlayingStorySoundtrack && rig.player.isStorySoundtrackAudible)
        #expect(rig.player.presentations == presentationsBefore)
        #expect(rig.player.queue.entries.map(\.item.id) == ["top1", "other"])

        rig.player.toggleStorySoundtrackMute()
        #expect(rig.audio.isMuted && rig.player.isPlaying && !rig.player.isStorySoundtrackAudible)

        rig.player.endStorySoundtrack()
        await rig.settle()
        #expect(!rig.audio.isMuted && rig.player.current?.id == "top1" && rig.player.isPlaying)
    }

    @Test func muteControlPausesSavedSoundtrackAndRespectsInitialMutedSetting() async {
        let rig = await started()
        #expect(await begin(songs("top1"), in: rig))
        #expect(rig.player.isStorySoundtrackAudible)

        rig.player.toggleStorySoundtrackMute()
        #expect(!rig.player.isPlaying && !rig.player.isStorySoundtrackAudible)
        rig.player.toggleStorySoundtrackMute()
        #expect(rig.player.isPlaying && rig.player.isStorySoundtrackAudible)
        rig.player.endStorySoundtrack()

        // Starting while globally muted avoids streaming until unmuted, and restores mute on close
        let mutedRig = await started()
        mutedRig.settings.value.muted = true
        mutedRig.player.apply(mutedRig.settings.value)
        #expect(mutedRig.player.beginStorySoundtrack(songs("top1")))
        await mutedRig.settle()
        #expect(!mutedRig.player.isPlaying && !mutedRig.player.isStorySoundtrackAudible)
        #expect(!mutedRig.music.calls.contains("stream top1"))

        mutedRig.player.toggleStorySoundtrackMute()
        await mutedRig.settle()
        await mutedRig.soundStarts()
        #expect(mutedRig.player.isPlaying && !mutedRig.audio.isMuted && mutedRig.player.isStorySoundtrackAudible)

        mutedRig.player.endStorySoundtrack()
        await mutedRig.settle()
        #expect(mutedRig.audio.isMuted)
    }

    @Test func resetsAndRestoresPerTrackStateAcrossReplay() async {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.ratings = ["prev1": .like, "top1": .none]
            $0.lyrics = ["prev1": Lyrics(lines: ["Prev"], source: "test"), "top1": Lyrics(lines: ["Top"], source: "test")]
            $0.markers = ["top1": Markers(replays: nil, chapters: [Chapter(title: "Intro", start: 0)])]
            $0.segments = ["top1": [SkipSegment(category: .musicOfftopic, start: 5, end: 15, length: 200)]]
        }
        _ = await started(rig)
        rig.settings.value.skipSegments = [.musicOfftopic]
        rig.player.apply(rig.settings.value)
        rig.player.showsLyrics = true
        await rig.play(songs("prev1", "prev2"))
        await rig.player.ratingLoad?.value
        await rig.player.lyricsLoad?.value
        rig.player.setLoop(start: 10, end: 30)
        let smartGenerationBefore = rig.player.smart.generation
        #expect(rig.player.rating == .like && rig.player.loop == 10...30)

        #expect(await begin([song("top1", video: true)], in: rig))
        await rig.player.ratingLoad?.value
        await rig.player.lyricsLoad?.value
        #expect(rig.player.loop == nil && rig.player.rating == .none)

        rig.player.endStorySoundtrack()
        await rig.settle()
        await rig.soundStarts()
        await rig.player.ratingLoad?.value
        await rig.player.lyricsLoad?.value
        #expect(rig.player.current?.id == "prev1" && rig.player.rating == .like)
        #expect(rig.player.loop == 10...30 && rig.audio.loops.last == 10...30)
        #expect(rig.player.smart.generation == smartGenerationBefore)
        #expect(rig.player.segments.isEmpty && rig.player.markers == nil)
        if case .loaded(let shown) = rig.player.lyrics {
            #expect(shown.lines.first == "Prev")
        } else {
            Issue.record("expected restored song lyrics")
        }
    }

    @Test func protectsPersistedSessionDuringReplay() async throws {
        let rig = await started().play(songs("prev1", "prev2"))
        rig.audio.currentTime = 30

        // Begin itself saves the place, so an app kill mid-Replay restores where the user was
        #expect(await begin(songs("top1", "top2"), in: rig))
        rig.player.persistSession()
        let saved = try #require(rig.store.load(SessionSnapshot.self, from: .session))
        #expect(saved.queue.map(\.id) == ["prev1", "prev2"] && saved.position == 30)

        let emptyRig = await started()
        #expect(emptyRig.player.beginStorySoundtrack(songs("top1")))
        await emptyRig.settle()
        emptyRig.player.persistSession()
        #expect(emptyRig.store.load(SessionSnapshot.self, from: .session) == nil)
    }

    @Test func signOutHandsTheQueueBackPaused() async {
        let rig = await started().play(songs("prev1", "prev2"))
        #expect(await begin(songs("top1"), in: rig))

        await rig.player.accountDidChange()
        await rig.settle()
        #expect(!rig.player.hasStorySoundtrack && !rig.player.isPlaying)
        #expect(rig.player.current?.id == "prev1" && rig.player.queue.entries.map(\.item.id) == ["prev1", "prev2"])
    }

    @Test func aPlaylistStillLoadingJoinsTheUserQueue() async {
        let rig = await started()
        rig.music.set {
            $0.playlistBatches["PL"] = [songs("a", "b"), songs("c")]
            $0.held = ["more PL#1"]
        }
        let section = TrackSection(title: "", tracks: songs("a", "b"), mode: .section)
        let page = Page(header: PageHeader(title: "List", playlistId: "PL"), sections: [.tracks(section)], more: .tracks(token: "PL#1"))
        await rig.player.play(page)
        await rig.soundStartsUnsettled()

        #expect(rig.player.beginStorySoundtrack(songs("top1")))
        await rig.soundStartsUnsettled()
        rig.music.release("more PL#1")
        await rig.settle()
        #expect(rig.player.queue.entries.map(\.item.id) == ["top1"])

        rig.player.endStorySoundtrack()
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "c"])
    }

    @Test func aLockScreenPauseOutranksResumingOnReturn() async {
        let rig = await started()
        #expect(await begin(songs("top1"), in: rig))

        rig.player.setStorySoundtrackBackgrounded(true)
        rig.player.setPaused(false)
        rig.player.setPaused(true)
        rig.player.setStorySoundtrackBackgrounded(false)
        #expect(!rig.player.isPlaying)
    }

    @Test func suppressesRepeatOneSmartShuffleAutoplayAndSleepTimer() async throws {
        let rig = await started()
        rig.settings.value.repeatMode = .one
        rig.settings.value.shuffle = .smart
        rig.settings.value.autoplay = true
        rig.player.apply(rig.settings.value)
        rig.music.set { $0.anyRadio = songs("rad1", "rad2") }
        await rig.play(songs("prev1", "prev2"), startAt: 0)
        rig.player.setSleepTimer(.songs(2))

        #expect(await begin(songs("top1", "top2"), in: rig))
        rig.player.handle(.finished)
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.current?.id == "top2" && rig.player.sleepTimer == .songs(2))

        // Wraps to top1 via effective repeat all without requesting autoplay or Smart Shuffle radios
        rig.player.handle(.finished)
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.current?.id == "top1")
        #expect(!rig.music.calls.contains("radio top1") && !rig.music.calls.contains("radio top2"))

        // A timed sleep firing during Replay stops close from auto-resuming the previous song
        rig.player.setSleepTimer(.at(.now.addingTimeInterval(0.05)))
        try await Task.sleep(for: .milliseconds(150))
        await rig.settle()
        #expect(!rig.player.isPlaying)
        rig.player.endStorySoundtrack()
        await rig.settle()
        #expect(rig.player.current?.id == "prev1" && !rig.player.isPlaying)
    }

    @Test func smartShuffleAsksAgainAfterReplayCutItsBatchShort() async {
        let rig = await started().play(songs("a", "b", "c", "d", "e"))
        let radios = ["a", "b", "c", "d", "e"].map { "radio \($0)" }
        rig.music.set { $0.held = Set(radios) }
        rig.settings.value.shuffle = .smart
        rig.player.apply(rig.settings.value)
        #expect(rig.player.smart.fetching)
        let generation = rig.player.smart.generation

        #expect(await begin(songs("top1"), in: rig))
        rig.player.endStorySoundtrack(resuming: false)
        #expect(!rig.player.smart.fetching && rig.player.smart.generation == generation)
        rig.player.topUpSmartShuffle()
        #expect(rig.player.smart.fetching && rig.player.smartShuffleTask != nil)
        for radio in radios { rig.music.release(radio) }
    }

    @Test func filtersLocalStreamsWhenOfflineConstrainedOrMeteredWhileIdle() async throws {
        let rig = await started()
        rig.player.downloads.index.singles.append(song("top2"))
        rig.player.downloads.index.songs["top2"] = DownloadedSong(track: song("top2"), stream: FakeMusic.stream("top2"), added: .now)
        try await addLocalFile("top3", to: rig)
        rig.player.downloads.follow(online: false, metered: false)

        #expect(await begin(songs("top1", "top2", "top3"), in: rig))
        #expect(rig.player.current?.id == "top2")
        #expect(rig.player.queue.entries.map(\.item.id) == ["top2", "top3"])
        rig.player.endStorySoundtrack()
        await rig.settle()

        // Adopting an already-playing downloaded track offline works without restarting
        await rig.play(songs("top2", "other"))
        let presentationsBefore = rig.player.presentations
        #expect(rig.player.beginStorySoundtrack(songs("top1", "top2")))
        #expect(!rig.player.isPlayingStorySoundtrack && rig.player.presentations == presentationsBefore)
        rig.player.endStorySoundtrack()

        // Zero local matches offline, constrained, or metered while idle return false
        let bareRig = await started()
        bareRig.player.downloads.follow(online: false, metered: false)
        #expect(!bareRig.player.beginStorySoundtrack(songs("top1", "top2")) && !bareRig.player.hasStorySoundtrack)
        bareRig.player.downloads.follow(online: true, metered: false, constrained: true)
        #expect(!bareRig.player.beginStorySoundtrack(songs("top1")))
        bareRig.player.downloads.follow(online: true, metered: true, constrained: false)
        #expect(!bareRig.player.beginStorySoundtrack(songs("top1")))
    }

    @Test func filtersBlockedTracksAndAdvancesSilentlyOnFailure() async {
        let rig = await started()
        rig.settings.value.blockedSongs = [Card(kind: .song, id: "top1", title: "", subtitle: "")]
        rig.music.set { $0.failing = ["top2"] }
        var receivedToasts: [String] = []
        let collect = Task { for await message in rig.player.toasts { receivedToasts.append(message) } }
        defer { collect.cancel() }

        #expect(await begin([song("top1"), song("top2"), song("top2"), song("top3")], in: rig))
        #expect(rig.player.current?.id == "top3")
        #expect(rig.player.queue.entries.map(\.item.id) == ["top2", "top3"] && receivedToasts.isEmpty)
        rig.player.endStorySoundtrack()

        // When every candidate fails, soundtrack stops quietly with zero error toasts
        rig.music.set { $0.failing = ["bad1", "bad2"] }
        #expect(rig.player.beginStorySoundtrack(songs("bad1", "bad2")))
        await rig.settle()
        #expect(!rig.player.isPlaying && receivedToasts.isEmpty)
    }

    @Test func preservesQueuedEntriesHandlesIdempotencyPausedLeadAndExternalPlay() async {
        let rig = await started().play(songs("prev1", "prev2"))
        rig.player.playNext([song("q1")])
        rig.player.addToQueue([song("q2")])

        #expect(await begin(songs("top1", "top2"), in: rig))
        #expect(rig.player.queue.entries.map(\.item.id) == ["top1", "top2"])
        #expect(!rig.player.queue.entries.contains { $0.isQueued })

        // Second begin while active is idempotent and preserves original snapshot
        #expect(rig.player.beginStorySoundtrack(songs("other")) && rig.player.current?.id == "top1")

        rig.player.endStorySoundtrack()
        await rig.settle()
        #expect(rig.player.queue.entries.map(\.item.id) == ["prev1", "q1", "q2", "prev2"])
        #expect(rig.player.queue.entries.map(\.isQueued) == [false, true, true, false])

        // Lead track loaded but paused does not adopt, and external play cancels Replay ownership
        let pausedRig = await started().play(songs("top1", "prev2"))
        pausedRig.player.setPaused(true)
        await pausedRig.settle()
        #expect(await begin(songs("top1", "top2"), in: pausedRig))
        #expect(pausedRig.player.isPlayingStorySoundtrack && pausedRig.player.isPlaying)

        pausedRig.player.play(songs("ext1"))
        await pausedRig.settle()
        await pausedRig.soundStarts()
        #expect(!pausedRig.player.hasStorySoundtrack)
        pausedRig.player.endStorySoundtrack()
        #expect(pausedRig.player.current?.id == "ext1" && pausedRig.player.isPlaying)
    }

    @Test func pausesTemporarySoundtrackInBackgroundAndResumesOnForeground() async {
        let rig = await started()
        #expect(await begin(songs("top1"), in: rig))

        rig.player.setStorySoundtrackBackgrounded(true)
        #expect(!rig.player.isPlaying)
        rig.player.setStorySoundtrackBackgrounded(false)
        #expect(rig.player.isPlaying)

        // Muted soundtrack stays paused across background round-trip
        rig.player.toggleStorySoundtrackMute()
        rig.player.setStorySoundtrackBackgrounded(true)
        rig.player.setStorySoundtrackBackgrounded(false)
        #expect(!rig.player.isPlaying)
        rig.player.endStorySoundtrack()

        // Adopted real track keeps playing in background
        let adoptedRig = await started().play(songs("top1"))
        #expect(adoptedRig.player.beginStorySoundtrack(songs("top1")))
        adoptedRig.player.setStorySoundtrackBackgrounded(true)
        #expect(adoptedRig.player.isPlaying)
    }
}
