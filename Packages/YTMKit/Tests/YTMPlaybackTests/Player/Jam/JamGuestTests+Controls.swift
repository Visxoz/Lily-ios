import Testing
@testable import YTMCore
@testable import YTMPlayback

extension JamGuestTests {
    @Test func guestControlsAreRequestsWithoutOptimisticChanges() async {
        let rig = await started()
        let connection = await join(rig, permissions: [.add, .control])
        await follow(rig, state(ms: 12_000))
        let player = rig.player
        player.togglePlayPause()
        player.setPaused(false)
        player.seek(to: 12.25)
        player.skip(by: 5)
        player.next()
        player.previous()
        player.jump(to: 1)
        player.jump(to: 7)
        player.playNext([song(first)])
        player.addToQueue([song(second)])
        player.playNext(songs(first, second))
        player.seek(to: .nan)
        await rig.settle()
        let actions: [JamAction] = [
            .pause, .play, .seek(ms: 12_250), .seek(ms: 17_000), .next, .previous, .jump(entryID: 5),
            .add(videoID: first, next: true), .add(videoID: second, next: false),
            .add(videoID: second, next: true), .add(videoID: first, next: true),
        ]
        #expect(connection.received == actions.map { .request(entryID: 4, action: $0) })
        #expect(player.current?.id == first && player.isPlaying)
        #expect(rig.audio.seeks.isEmpty)
    }

    @Test func guestCannotReplaceEditOrReorderTheWindowOrChangeModes() async throws {
        let rig = await started().play(songs("one", "two"))
        let taken = try #require(rig.player.clearUpcoming())
        let connection = await join(rig, permissions: [])
        await follow(rig, state())
        let player = rig.player
        let before = Array(player.queue.items)
        let tracks = songs("other")
        let section = TrackSection(title: "", tracks: tracks, mode: .section)
        let card = Card(song: song("other"))
        #expect(!player.play(tracks, shuffle: true))
        player.play(section, at: 0)
        await player.play(card)
        await player.play(Page(sections: [.tracks(section)]))
        await player.play(songId: "other", at: 10)
        player.startRadio(from: song("other"))
        await player.startRadio(from: card)
        await player.startRadio(playlistId: "playlist")
        player.pickVersion(song("other"), for: song(first))
        player.playNext(tracks)
        player.addToQueue(tracks)
        player.next()
        player.previous()
        player.jump(to: 1)
        player.seek(to: 5)
        player.skip(by: 15)
        player.setLoop(start: 0, end: 10)
        player.cycleRepeat()
        player.cycleShuffle()
        player.setRepeat(.all)
        player.setShuffle(.smart)
        player.moveQueue(fromOffsets: [1], toOffset: 0)
        player.playNext(queueOffsets: [1])
        #expect(player.clearUpcoming() == nil)
        #expect(player.removeFromQueue(atOffsets: [1]) == nil)
        #expect(!player.putBack(taken))
        #expect(!player.beginStorySoundtrack(tracks))
        await rig.settle()
        #expect(Array(player.queue.items) == before && player.current?.id == first)
        #expect(player.loop == nil && player.isPlaying && rig.audio.seeks.isEmpty)
        #expect(rig.settings.value.shuffle == .off && rig.settings.value.repeatMode == .off)
        #expect(connection.received.isEmpty)
        #expect(!rig.music.calls.contains("radio other"))
    }

    @Test func guestSheetPausesOnlyThisPhoneEvenWithPlaybackControl() async {
        let rig = await started()
        let connection = await join(rig, permissions: [.control])
        await follow(rig, state())
        let player = rig.player
        player.setJamPausedHere(true)
        connection.now += 4_000
        player.receiveJamGuest(state())
        #expect(!player.isPlaying && player.jam?.pausedHere == true)
        player.setJamPausedHere(false)
        #expect(player.isPlaying && player.jam?.pausedHere == false)
        #expect(player.currentTime == 4)
        player.togglePlayPause()
        await rig.settle()
        #expect(connection.received == [.request(entryID: 4, action: .pause)])
        #expect(player.isPlaying)
    }

    @Test func theHostPressingPlayWaitsForListeningToEnd() async throws {
        let rig = await started()
        _ = await join(rig)
        await follow(rig, state())
        let player = rig.player
        player.receiveJamGuest(state(playing: false))
        let session = FakeListeningSession()
        player.listeningSession = session
        #expect(!player.isPlaying)
        try await player.whileListening(lost: {}) { @MainActor in
            player.receiveJamGuest(state())
            #expect(!player.isPlaying)
        }
        #expect(player.isPlaying && player.jam?.pausedHere == false)
        #expect(session.log == ["begin", "end"])
    }

    @Test func pauseStopsThisPhoneWhenTheHostNeverAnswers() async throws {
        let rig = await started()
        let connection = await join(rig, permissions: [.control])
        await follow(rig, state())
        let player = rig.player
        let guest = try #require(player.jamGuest)
        for undo in [{ player.setPaused(false) }, { player.next() }] {
            player.setPaused(true)
            #expect(guest.unanswered != nil)
            undo()
            #expect(guest.unanswered == nil)
        }
        guest.patience = .zero
        player.setPaused(true)
        #expect(player.isPlaying)
        // A song change in between looks like an answer
        player.receiveJamGuest(state(playing: false))
        guest.lastResume = nil
        player.receiveJamGuest(state())
        await guest.unanswered?.value
        #expect(!player.isPlaying && player.jam?.pausedHere == true)
        player.receiveJamGuest(state())
        #expect(!player.isPlaying)
        player.setPaused(false)
        #expect(player.isPlaying)
        await rig.settle()
        #expect(connection.received == [.pause, .play, .pause, .next, .pause].map { .request(entryID: 4, action: $0) })
    }

    @Test func anAnsweredPauseLeavesOnlyTheHostPausedAndOnePressUndoesBoth() async throws {
        let rig = await started()
        let connection = await join(rig, permissions: [.control])
        await follow(rig, state())
        let player = rig.player
        let guest = try #require(player.jamGuest)
        guest.patience = .zero
        player.setPaused(true)
        player.receiveJamGuest(state(playing: false))
        await guest.unanswered?.value
        #expect(!player.isPlaying && player.jam?.pausedHere == false)
        player.setJamPausedHere(true)
        player.setPaused(false)
        #expect(player.jam?.pausedHere == false && !player.isPlaying)
        await rig.settle()
        #expect(connection.received == [.pause, .play].map { .request(entryID: 4, action: $0) })
    }

    @Test func pausingWhatTheHostAlreadyPausedKeepsFollowing() async {
        let rig = await started()
        _ = await join(rig, permissions: [.control])
        await follow(rig, state(playing: false))
        rig.player.setPaused(true)
        #expect(rig.player.jamGuest?.unanswered == nil)
        rig.player.receiveJamGuest(state())
        #expect(rig.player.isPlaying)
    }

    @Test func aHostCannotFlickPlaybackOnAndOff() async throws {
        let rig = await started()
        _ = await join(rig)
        await follow(rig, state())
        let player = rig.player
        let guest = try #require(player.jamGuest)
        var resumes = 0
        for _ in 0..<50 {
            player.receiveJamGuest(state(playing: false))
            #expect(!player.isPlaying)
            player.receiveJamGuest(state())
            if player.isPlaying { resumes += 1 }
        }
        #expect(resumes == 1 && !player.isPlaying)
        // The last word was play, so it still plays with no message or tick to prompt it
        await guest.correction?.value
        #expect(player.isPlaying)
    }

    @Test func aWaitingSeekCannotHoldUpPlay() async throws {
        let rig = await started()
        _ = await join(rig)
        await follow(rig, state())
        let player = rig.player
        let guest = try #require(player.jamGuest)
        guest.lastCorrection = .now
        guest.lastResume = .now - .milliseconds(1_900)
        player.receiveJamGuest(state(ms: 20_000, playing: false))
        #expect(guest.correction != nil && !player.isPlaying)
        player.receiveJamGuest(state(ms: 20_000))
        await guest.correction?.value
        #expect(player.isPlaying)
    }

    @Test func automaticPausesNeverBecomeRequestsEvenWithControl() async {
        let rig = await started()
        rig.settings.value.pauseAtZeroVolume = true
        let connection = await join(rig, permissions: [.control])
        await follow(rig, state())
        let player = rig.player
        for pause in 0..<5 {
            switch pause {
            case 0: player.outputUnplugged()
            case 1: player.volumeTurnedDown()
            case 2: player.setPaused(true, user: false)
            case 3:
                player.setSleepTimer(.at(.now))
                await player.sleepWait?.value
            default:
                player.setSleepTimer(.endOfSong)
                player.handle(.finished)
            }
            #expect(!player.isPlaying && player.jam?.pausedHere == true)
            connection.now += 2_000
            player.receiveJamGuest(state())
            #expect(!player.isPlaying)
            player.setPaused(false, user: pause != 2)
            #expect(player.isPlaying && player.jam?.pausedHere == false)
            #expect(player.currentTime == Double(pause + 1) * 2)
        }
        await rig.settle()
        #expect(connection.received.isEmpty)
    }

    @Test func localPauseStaysPutThroughSongChangesAndGuestFailuresStayLocal() async {
        let rig = await started()
        let connection = await join(rig, permissions: [])
        await follow(rig, state())
        rig.player.togglePlayPause()
        rig.player.receiveJamGuest(state(5))
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.audio.played.count == 1)
        #expect(rig.player.jam?.pausedHere == true)
        #expect(!rig.player.isLoadingJamSong)
        rig.player.receiveJamGuest(state(4))
        rig.player.jamGuest?.starts = JamStarts()
        rig.player.setPaused(false)
        await rig.player.jamGuest?.lookup?.value
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.isPlaying)
        rig.player.playbackFailed("private", "unavailable")
        rig.player.receiveJamGuest(state(4))
        await rig.settle()
        #expect(rig.player.jam?.entryID == 4 && rig.player.jam?.sittingOut == true)
        #expect(!rig.player.isPlaying && connection.received.isEmpty)
        #expect(rig.audio.played.count == 2)
    }
}
