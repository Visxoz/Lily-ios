import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct JamGuestTests {
    private let first = "ABCDEFGHIJK"
    private let second = "LMNOPQRSTUV"

    private func entry(_ id: UInt32, _ video: String) -> JamEntry {
        JamEntry(entryID: id, videoID: video, title: "**from a peer**", artist: "Untrusted", durationS: 500, isVideo: false, addedBySlot: 0)
    }

    private func state(_ entry: UInt32 = 4, ms: UInt32 = 0, playing: Bool = true, rev: UInt32 = 2) -> JamMessage {
        .state(JamState(queueRev: rev, entryID: entry, positionMs: ms, atRelayMs: 1_000_000, playing: playing))
    }

    private func join(_ rig: Rig, permissions: JamPermissions = [.add], entries: [JamEntry]? = nil) async -> FakeJam {
        let connection = FakeJam()
        rig.player.connectJam(connection, hosting: nil)
        connection.emit(.connected)
        connection.emit(.message(.roster(members: [JamMember(slot: 0, name: "Host")], permissions: permissions), from: 0))
        connection.emit(.message(.queue(rev: 2, entries: entries ?? [entry(4, first), entry(5, second)]), from: 0))
        await rig.settle()
        #expect(rig.player.jam?.status == .connected)
        return connection
    }

    private func follow(_ rig: Rig, _ message: JamMessage) async {
        rig.player.receiveJamGuest(message)
        await rig.player.jamGuest?.lookup?.value
        await rig.settle()
        await rig.soundStarts()
        await rig.player.jamGuest?.preparing?.value
        await rig.settle()
    }

    /// Long enough for the play to count
    private func listen(_ rig: Rig) {
        for position in [0.0, 40] {
            rig.player.recorder.heard(position: position, length: 500, speed: 1_000, reporting: false)
        }
    }

    @Test func guestArtworkUsesLocalTracksAndOneLookupForMissingSongs() async {
        let rig = Rig()
        let a = first, b = second, c = "12345678901"
        let image = "https://i.ytimg.com/vi/\(a)/mqdefault.jpg"
        rig.music.set {
            $0.signedIn = true
            $0.premium[a] = true
            $0.jamTracks[a] = Track(id: a, title: "Album track", thumbnail: image)
            $0.jamTracks[b] = Track(id: b, title: "Another song", thumbnail: image + "?b")
        }
        _ = await started(rig)
        let rows = [entry(4, a), entry(5, b), entry(6, ""), entry(7, b), entry(8, c)]
        let connection = await join(rig, entries: rows)
        await follow(rig, state(playing: false))
        #expect(rig.player.stream?.isPremium == true)
        #expect(rig.player.jam?.thumbnail(for: rows[0]) == image)
        #expect(rig.player.jam?.thumbnail(for: rows[1]) == nil)
        await rig.player.loadJamArtwork()
        await rig.player.loadJamArtwork()
        #expect(rig.music.calls.filter { $0.hasPrefix("jam ") } == ["jam \(a)", "jam \(b) \(c)"])
        #expect(rig.player.jam?.thumbnail(for: rows[2]) == nil)
        #expect(rig.player.jam?.thumbnail(for: rows[3]) == image + "?b")
        #expect(!rig.player.isPlaying && connection.received.isEmpty)
        rig.player.receiveJamGuest(.queue(rev: 3, entries: [rows[1]]))
        #expect(rig.player.jam?.thumbnail(for: rows[0]) == nil)
        rig.player.jamGuest?.starts = JamStarts()
        rig.player.receiveJamGuest(state(5, rev: 3))
        #expect(rig.player.jamGuest?.lookup == nil && !rig.player.isLoadingJamSong)
        #expect(rig.player.current?.title == "Another song")
        #expect(!rig.music.calls.contains("jam \(b)"))
    }

    @Test func skippingKeepsThePlayerOpenUntilLocalChecksFinish() async {
        let rig = await started()
        let id = second
        let key = "jam \(id)"
        rig.music.set { $0.held.insert(key) }
        _ = await join(rig)
        #expect(!rig.player.isLoadingJamSong)
        #expect(!rig.player.canAutomix)
        await follow(rig, state(playing: false))
        rig.player.jamGuest?.starts = JamStarts()
        rig.player.receiveJamGuest(state(5))
        await rig.settle()
        #expect(rig.player.current == nil && rig.player.isLoadingJamSong)
        #expect(rig.audio.played.count == 1 && !rig.music.calls.contains("stream \(id)"))
        rig.music.release(key)
        await rig.player.jamGuest?.lookup?.value
        #expect(rig.player.current?.id == id && !rig.player.isLoadingJamSong)
    }

    @Test func replacingTheQueueDuringALookupKeepsThePlayerOpen() async {
        let rig = await started()
        let key = "jam \(first)"
        rig.music.set { $0.held.insert(key) }
        _ = await join(rig)
        rig.player.receiveJamGuest(state())
        await rig.settle()
        rig.player.receiveJamGuest(.queue(rev: 3, entries: [entry(5, second)]))
        #expect(rig.player.isLoadingJamSong)
        rig.music.release(key)
        await rig.player.jamGuest?.lookup?.value
        #expect(rig.player.isLoadingJamSong && rig.audio.played.isEmpty)
        rig.player.jamGuest?.starts = JamStarts()
        await follow(rig, state(5, rev: 3))
        #expect(!rig.player.isLoadingJamSong && rig.player.current?.id == second)
    }

    @Test func aCachedCoverCannotBypassTheAIFilter() async {
        let rig = await started()
        let id = first
        let key = "aiTag \(id)"
        rig.settings.value.blockAI = true
        rig.music.set {
            $0.aiTagged = [id]
            $0.held.insert(key)
        }
        _ = await join(rig)
        await rig.player.loadJamArtwork()
        #expect(rig.player.jam?.tracks[id] != nil)
        rig.player.receiveJamGuest(state())
        await rig.settle()
        #expect(rig.music.calls.contains(key) && rig.player.isLoadingJamSong)
        rig.music.release(key)
        await rig.player.jamGuest?.lookup?.value
        #expect(rig.player.jam?.sittingOut == true && !rig.player.isLoadingJamSong)
        #expect(rig.player.current == nil && rig.audio.played.isEmpty)
    }

    @Test func guestArtworkIgnoresPrivateBlockedAndUnrelatedResults() async {
        let rig = await started()
        let a = first, b = second, c = "12345678901"
        rig.settings.value.explicitFilter = .skip
        rig.music.set {
            $0.jamTracks[a] = Track(id: a, title: "Private", thumbnail: "private", isUpload: true)
            $0.jamTracks[b] = Track(id: b, title: "Blocked", thumbnail: "blocked", isExplicit: true)
            $0.jamTracks[c] = Track(id: "unrequested", title: "Wrong song", thumbnail: "wrong")
        }
        _ = await join(rig, entries: [entry(4, a), entry(5, b), entry(6, c)])
        await rig.player.loadJamArtwork()
        #expect(rig.player.jam?.tracks.isEmpty == true)
        #expect(rig.audio.played.isEmpty)
    }

    @Test func lateArtworkCannotReachAnotherJamWithTheSameSong() async {
        let rig = await started()
        let key = "jam \(first)"
        rig.music.set { $0.held.insert(key) }
        let rows = [entry(4, first)]
        _ = await join(rig, entries: rows)
        let lookup = Task { await rig.player.loadJamArtwork() }
        await rig.settle()
        #expect(rig.music.calls.contains(key))
        rig.player.leaveJam()
        _ = await join(rig, entries: rows)
        rig.music.release(key)
        await lookup.value
        #expect(rig.player.jam?.tracks.isEmpty == true)
    }

    @Test func pausingDuringALookupKeepsTheCoverWithoutStartingAudio() async {
        for id in [first, second] {
            let rig = await started()
            let key = "jam \(id)"
            rig.music.set {
                $0.jamTracks[id] = Track(id: id, title: "Song", thumbnail: "cover")
                $0.held.insert(key)
            }
            _ = await join(rig)
            rig.player.receiveJamGuest(state())
            if id == second {
                await rig.player.jamGuest?.lookup?.value
                await rig.settle()
                await rig.soundStarts()
            }
            await rig.settle()
            #expect(rig.music.calls.contains(key))
            rig.player.setPaused(true)
            let lookup = rig.player.jamGuest?.lookup ?? rig.player.jamGuest?.preparing
            rig.music.release(key)
            await lookup?.value
            await rig.player.loadJamArtwork()
            #expect(!rig.player.isPlaying && rig.player.jam?.tracks[id]?.thumbnail == "cover")
            #expect(rig.music.calls.filter { $0 == key }.count == 1)
            #expect(!rig.music.calls.contains("stream \(id)"))
        }
    }

    @Test func replacingTheQueueCannotFetchUnlimitedArtwork() async {
        let rig = await started()
        _ = await join(rig, entries: [])
        for rev in 3...5 {
            let rows = (0..<JamMessage.queueLimit).map { index in
                entry(UInt32(index), String(10_000_000_000 + rev * JamMessage.queueLimit + index))
            }
            rig.player.receiveJamGuest(.queue(rev: UInt32(rev), entries: rows))
            await rig.player.loadJamArtwork()
        }
        #expect(rig.music.calls.filter { $0.hasPrefix("jam ") }.count == 2)
        #expect(rig.player.jam?.tracks.isEmpty == true)
    }

    @Test func waitingAndDeniedLeavePlaybackAlone() async {
        let rig = await started().play(songs("mine", "other"))
        let connection = FakeJam()
        rig.player.connectJam(connection, hosting: nil)
        connection.emit(.waiting)
        await rig.settle()
        rig.player.setJamPausedHere(true)
        #expect(rig.player.jam?.localSlot == nil)
        #expect(rig.player.isPlaying && rig.player.current?.id == "mine")
        #expect(rig.player.jamGuest == nil)
        connection.emit(.closed(.denied))
        await rig.settle()
        #expect(rig.player.jam == nil && rig.player.current?.id == "mine")
        #expect(rig.player.isPlaying && rig.audio.played.count == 1)
    }

    @Test(arguments: [true, false])
    func reconnectForgetsPendingSongsAndWaitsForTheNewPlayhead(_ hostDropped: Bool) async {
        let rig = await started()
        let connection = await join(rig)
        let key = "jam \(first)"
        rig.music.set { $0.held.insert(key) }
        rig.player.receiveJamGuest(state())
        await rig.settle()
        let lookup = rig.player.jamGuest?.lookup
        #expect(rig.music.calls.contains(key))
        rig.player.receiveJamGuest(state(5, rev: 3))
        #expect(rig.player.jamGuest?.waiting?.entryID == 5)
        connection.emit(hostDropped ? .hostAway : .reconnecting)
        await rig.settle()
        #expect(lookup?.isCancelled == true)
        #expect(!rig.player.isLoadingJamSong)
        #expect(rig.player.jamGuest?.waiting == nil && rig.player.jamGuest?.state == nil)
        connection.emit(hostDropped ? .hostBack : .connected)
        connection.emit(.message(.queue(rev: 3, entries: [entry(5, second)]), from: 0))
        rig.music.release(key)
        await lookup?.value
        await rig.settle()
        #expect(rig.player.jamGuest?.retry == nil && rig.player.jamGuest?.state == nil)
        #expect(rig.audio.played.isEmpty && !rig.music.calls.contains("jam \(second)"))
        rig.player.receiveJamGuest(state(5, ms: 12_000, rev: 3))
        await rig.player.jamGuest?.retry?.value
        await rig.player.jamGuest?.lookup?.value
        await rig.settle()
        #expect(rig.audio.played.count == 1 && rig.audio.played.last?.from == 12)
    }

    @Test func guestSlotSurvivesDuplicateNamesAndReconnects() async {
        let rig = await started()
        let link = FakeJam()
        rig.player.connectJam(link, hosting: nil)
        let members = [0, 2, 7].map { JamMember(slot: UInt8($0), name: "Guest") }
        link.emit(.connected)
        link.emit(.message(.roster(members: members, permissions: []), from: 0))
        await rig.settle()
        #expect(rig.player.jam?.awaitingApproval == false)
        #expect(rig.player.jam?.localSlot == nil)
        link.emit(.message(.roster(members: members, permissions: [], recipient: 7), from: 0))
        await rig.settle()
        #expect(rig.player.jam?.localSlot == 7)
        #expect(rig.player.jam?.members == members)
        link.emit(.reconnecting)
        await rig.settle()
        #expect(rig.player.jam?.localSlot == 7)
        link.emit(.connected)
        link.emit(.message(.roster(members: [members[0], members[2]], permissions: [.control], recipient: 7), from: 0))
        await rig.settle()
        #expect(rig.player.jam?.localSlot == 7)
        #expect(rig.player.jam?.members.last?.slot == 7)
    }

    @Test func restoresMyQueuePausedAndKeepsGuestMetadataOutOfSavedPlayback() async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        _ = await started(rig)
        rig.settings.value.youtubeHistory = true
        rig.settings.value.speed = 1.3
        rig.settings.value.skipSilence = true
        await rig.play(songs("mine", "other"))
        rig.player.addToQueue(songs("saved"))
        rig.player.setLoop(start: 12, end: 22)
        rig.audio.currentTime = 18
        let mine = Array(rig.player.queue.items)
        let connection = await join(rig)
        #expect(rig.player.loop == nil && rig.audio.speed == 1 && !rig.audio.skipSilence)
        connection.now += 500
        await follow(rig, state(ms: 11_000))
        #expect(rig.audio.played.last?.from == 11.5)
        #expect(rig.player.current == song(first))
        #expect(!rig.history.history.tracks.contains(song(first)))
        listen(rig)
        #expect(rig.history.history.tracks.first == song(first))
        #expect(!rig.music.calls.contains("report \(first)"))
        #expect(!rig.history.history.tracks.contains { $0.title.contains("peer") })
        #expect(await rig.scrobblers[0].nowPlaying.contains(first))
        rig.player.persistSession()
        let saved = await SessionSnapshot.load(from: rig.store)
        #expect(saved?.queue == mine && saved?.position == 18)
        rig.player.leaveJam()
        #expect(Array(rig.player.queue.items) == mine && rig.player.sessionPosition == 18)
        #expect(!rig.player.isPlaying && rig.audio.speed == 1.3 && rig.audio.skipSilence)
        rig.player.togglePlayPause()
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.music.calls.filter { $0 == "report mine" }.count == 1)
    }

    @Test func closureAccountChangeAndHostTimeoutRestoreTheSavedQueue() async {
        for exit in 0..<3 {
            let rig = await started().play(songs("my song"))
            let connection = await join(rig)
            await follow(rig, state())
            switch exit {
            case 0: connection.emit(.closed(.ended))
            case 1:
                connection.emit(.hostAway)
                await rig.settle()
                #expect(rig.player.isPlaying)
                rig.player.handle(.finished)
                #expect(!rig.player.isPlaying && rig.player.current?.id == first)
                connection.emit(.closed(.hostGone))
            default: await rig.player.accountDidChange()
            }
            await rig.settle()
            #expect(rig.player.jam == nil && rig.player.jamGuest == nil)
            #expect(rig.player.current?.id == "my song" && !rig.player.isPlaying)
        }
    }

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

    @Test func aFailedLookAheadIsAskedAgainWhenItsSongPlays() async {
        let rig = await started()
        let key = "jam \(second)"
        rig.music.set { $0.failing.insert(key) }
        _ = await join(rig)
        await follow(rig, state())
        #expect(rig.music.calls.contains(key))
        rig.music.set { $0.failing.remove(key) }
        rig.player.jamGuest?.starts = JamStarts()
        await follow(rig, state(5))
        #expect(rig.player.current?.id == second && rig.player.jam?.sittingOut == false)
    }

    @Test(arguments: [JamEvent.reconnecting, .hostAway])
    func aSongSatOutPlaysAgainOnceTheConnectionIsBack(lost: JamEvent) async {
        let rig = await started()
        let connection = await join(rig)
        await follow(rig, state())
        rig.player.sitOutJamSong()
        #expect(rig.player.jam?.sittingOut == true)
        connection.emit(lost)
        connection.emit(lost == .hostAway ? .hostBack : .connected)
        connection.emit(.message(.queue(rev: 2, entries: [entry(4, first), entry(5, second)]), from: 0))
        await rig.settle()
        rig.player.jamGuest?.starts = JamStarts()
        await follow(rig, state())
        #expect(rig.player.jam?.sittingOut == false && rig.player.current?.id == first)
        #expect(rig.audio.played.count == 2)
    }

    @Test func aGuestsDamagedCopyIsStreamedBeforeSittingOut() async {
        let rig = await started()
        _ = await join(rig)
        await follow(rig, state())
        rig.player.playbackFailed("private", "unavailable", fromCopy: true)
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.jam?.sittingOut == false && rig.audio.played.count == 2)
        rig.player.playbackFailed("private", "unavailable", fromCopy: false)
        #expect(rig.player.jam?.sittingOut == true)
    }

    @Test func aPausedGuestsLosslessSongReloadsPausedThenPlaysOn() async {
        let rig = await started()
        _ = await join(rig, entries: [entry(4, "jamlosspaus")])
        await follow(rig, state())
        rig.player.stream?.itag = Monochrome.itag
        rig.player.losslessInForce = true
        rig.player.setJamPausedHere(true)
        #expect(rig.player.followQuality())
        await rig.settle()
        await rig.soundStarts()
        #expect(!rig.player.isPlaying && rig.audio.played.count == 2 && rig.audio.played.last?.paused == true)
        rig.player.setJamPausedHere(false)
        #expect(rig.player.isPlaying)
    }

    @Test func choosingASongWhileWaitingToBeLetInUndoesThePause() async {
        let rig = await started().play(songs("a", "b"))
        let connection = FakeJam()
        rig.player.connectJam(connection, hosting: nil)
        connection.emit(.waiting)
        await rig.settle()
        rig.player.setPaused(true)
        #expect(rig.player.jam?.pausedHere == true)
        rig.player.next()
        #expect(rig.player.isPlaying && rig.player.jam?.pausedHere == false)
    }

    /// Its own songs, as Monochrome's misses outlast the test
    @Test(arguments: ["jamlossless", "jamlosslost"])
    func aGuestsFailedLosslessCopyFallsBackBeforeSittingOut(id: String) async {
        let rig = await started()
        func fail() {
            if id == "jamlosslost" { rig.player.connectionLost() } else { rig.player.playbackFailed("private", "unavailable") }
        }
        _ = await join(rig, entries: [entry(4, id)])
        await follow(rig, state())
        rig.player.stream?.itag = Monochrome.itag
        fail()
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.jam?.sittingOut == false && rig.audio.played.count == 2)
        #expect(rig.player.stream?.isLossless == false)
        fail()
        #expect(rig.player.jam?.sittingOut == true)
    }

    @Test func filtersAndUnshareableEntriesNeverStartASongOrAdvanceTheQueue() async {
        for reason in 0..<6 {
            let rig = await started()
            let id = first
            switch reason {
            case 0: rig.settings.value.blockedArtists = song(id).artists
            case 1:
                rig.settings.value.explicitFilter = .skip
                rig.music.set { $0.jamTracks[id] = Track(id: id, title: "Explicit", isExplicit: true) }
            case 2:
                rig.player.applied?.blockAI = true
                rig.settings.value.blockAI = true
                rig.music.set { $0.aiTagged = [id] }
            case 3: rig.music.set { $0.jamTracks[id] = song("different") }
            case 4: rig.music.set { $0.failing = ["jam \(id)"] }
            default: break
            }
            let connection = await join(rig, permissions: [.control], entries: [entry(4, reason == 5 ? "" : id)])
            await follow(rig, state())
            #expect(rig.audio.played.isEmpty && connection.received.isEmpty)
            #expect(rig.player.jam?.sittingOut == true && rig.player.jam?.entryID == 4)
            #expect(!rig.music.calls.contains("stream \(id)"))
        }
    }

    @Test func seeksOnlyForDriftOverThreeTenthsAndOnlyOnceInFiveSeconds() async {
        let rig = await started()
        let connection = await join(rig)
        await follow(rig, state())
        connection.now += 300
        for _ in 0..<10 { rig.player.onTick() }
        #expect(rig.audio.seeks.isEmpty)
        connection.now += 1
        for _ in 0..<10 { rig.player.onTick() }
        #expect(rig.audio.seeks == [0.301])
        rig.player.receiveJamGuest(state(ms: 20_000, playing: false))
        #expect(!rig.player.isPlaying && rig.audio.seeks.count == 1)
        rig.player.jamGuest?.lastCorrection = .now - .seconds(5)
        rig.player.receiveJamGuest(state(ms: 21_000, playing: false))
        #expect(rig.audio.seeks == [0.301, 21])
        #expect(connection.received.isEmpty)
    }

    @Test func missingRevisionRequestsOneResyncAndKeepsOnlyTheLatestState() async {
        let rig = await started()
        let connection = await join(rig)
        rig.player.receiveJamGuest(state(ms: 1_000, rev: 3))
        rig.player.receiveJamGuest(state(ms: 2_000, rev: 3))
        await rig.settle()
        #expect(connection.received == [.request(entryID: 4, action: .resync)])
        #expect(rig.audio.played.isEmpty)
        await follow(rig, .queue(rev: 3, entries: [entry(4, first)]))
        #expect(rig.audio.played.last?.from == 2)
    }

    @Test func slowLookupsCountFromPlaybackForBothStartLimits() {
        var starts = JamStarts()
        #expect(starts.wait(at: 0) == 0)
        starts.started(at: 10_000)
        #expect(starts.wait(at: 10_999) == 1)
        for i in 11...29 { #expect(starts.wait(at: Int64(i) * 1_000) == 0) }
        #expect(starts.wait(at: 60_000) == 10_000)
        #expect(starts.wait(at: 70_000) == 0)
        starts.started(at: 74_000)
        for i in 75...93 { #expect(starts.wait(at: Int64(i) * 1_000) == 0) }
        #expect(starts.wait(at: 130_000) == 4_000)
        #expect(starts.wait(at: 134_000) == 0)
    }

    @Test func limitUsesARollingMinuteAndCoalescesQuickChanges() async throws {
        var starts = JamStarts()
        #expect(starts.wait(at: 0) == 0)
        #expect(starts.wait(at: 999) == 1)
        for i in 1...19 { #expect(starts.wait(at: Int64(i) * 1_000) == 0) }
        #expect(starts.wait(at: 20_000) == 40_000)
        #expect(starts.wait(at: 59_999) == 1)
        #expect(starts.wait(at: 60_000) == 0)
        let rig = await started()
        rig.player.downloads.follow(online: true, metered: true)
        let connection = await join(rig)
        let beforePlayback = JamClock.ticks
        await follow(rig, state())
        #expect(!rig.music.calls.contains("jam \(second)"))
        let guest = try #require(rig.player.jamGuest)
        var recorded = guest.starts
        #expect(recorded.wait(at: beforePlayback) > 0)
        // Settling the player can take a second on a busy Mac. Put both changes just after the start.
        guest.starts.started(at: JamClock.ticks)
        rig.player.receiveJamGuest(state(5))
        rig.player.receiveJamGuest(state(5, ms: 33_000))
        #expect(rig.audio.played.count == 1 && rig.player.jamGuest?.retry != nil)
        #expect(rig.player.isLoadingJamSong && rig.player.jam?.sittingOut == false)
        await rig.player.jamGuest?.retry?.value
        await rig.player.jamGuest?.lookup?.value
        await rig.settle()
        #expect(rig.audio.played.last?.from == 33 && rig.audio.played.count == 2)
        #expect(!rig.player.isLoadingJamSong)
        #expect(connection.received.isEmpty)
    }

    @Test func playNextIntoAnEmptyJamKeepsItsOrder() async {
        let rig = await started()
        let connection = await join(rig, entries: [])
        rig.player.playNext(songs(first, second))
        await rig.settle()
        #expect(connection.received == [first, second].map { .request(entryID: 0, action: .add(videoID: $0, next: false)) })
    }

    @Test func emptyWindowNeedsNoResyncAndAPausedSongDoesNotCountUntilPlay() async {
        let rig = await started()
        let connection = await join(rig, permissions: [.control], entries: [])
        rig.player.receiveJamGuest(state(0, playing: false))
        await rig.settle()
        #expect(connection.received.isEmpty && rig.player.current == nil)
        #expect(!rig.player.isLoadingJamSong)
        rig.player.receiveJamGuest(.queue(rev: 3, entries: [entry(4, first)]))
        await follow(rig, state(playing: false, rev: 3))
        #expect(!rig.player.isPlaying && rig.audio.played.last?.paused == true)
        rig.player.setPaused(true, user: false)
        rig.player.setPaused(false, user: false)
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.player.jam?.pausedHere == false)
        #expect(rig.history.history.tracks.isEmpty && connection.received.isEmpty)
        rig.player.receiveJamGuest(state(rev: 3))
        await rig.settle()
        // Only once it counts, or a host skipping along would push out this phone's own history
        #expect(rig.player.isPlaying && rig.history.history.tracks.isEmpty)
        listen(rig)
        #expect(rig.history.history.tracks == [song(first)] && rig.history.history.skipped.isEmpty)
    }

    @Test func unplugWhileWaitingPreventsPlaybackAfterApproval() async {
        let rig = await started()
        let connection = FakeJam()
        rig.player.connectJam(connection, hosting: nil)
        connection.emit(.waiting)
        await rig.settle()
        rig.player.outputUnplugged()
        connection.emit(.connected)
        connection.emit(.message(.queue(rev: 2, entries: [entry(4, first)]), from: 0))
        connection.emit(.message(state(), from: 0))
        await rig.settle()
        #expect(rig.player.jam?.pausedHere == true)
        #expect(connection.received.isEmpty && rig.audio.played.isEmpty)
        #expect(!rig.music.calls.contains("jam \(first)"))
    }

    @Test func lateMetadataCannotReplaceMusicAfterLeaving() async {
        let rig = await started().play(songs("original", "blocked", "kept"))
        let key = "jam \(first)"
        rig.music.set { $0.held.insert(key) }
        let connection = await join(rig)
        rig.player.receiveJamGuest(state())
        let lookup = rig.player.jamGuest?.lookup
        await rig.settle()
        rig.player.leaveOutBlocked(Blocked(songs: ["blocked"]))
        rig.player.leaveJam()
        rig.music.release(key)
        await lookup?.value
        await rig.settle()
        #expect(rig.player.current?.id == "original" && !rig.player.isPlaying)
        #expect(Array(rig.player.queue.items) == songs("original", "kept"))
        #expect(rig.audio.played.count == 1 && connection.received.isEmpty)
    }

    @Test func nextSongIsPredictedOnceWithNoNetworkRequestToHost() async {
        let rig = await started()
        let connection = await join(rig, entries: [entry(4, first), entry(5, second), entry(6, first)])
        await follow(rig, state())
        rig.player.handle(.finished)
        await rig.player.jamGuest?.retry?.value
        await rig.player.jamGuest?.lookup?.value
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.current?.id == second && rig.player.isPlaying)
        #expect(rig.music.calls.filter { $0 == "jam \(second)" }.count == 1)
        rig.player.handle(.finished)
        #expect(!rig.player.isPlaying && rig.player.current?.id == second)
        #expect(connection.received.isEmpty)
    }

    @Test func saveNeverOffersThePersonalQueueWhileWaiting() async {
        let rig = await started().play(songs("mine", "alsoMine"))
        let connection = FakeJam()
        rig.player.connectJam(connection, hosting: nil)
        #expect(rig.player.queuePlaylist == nil)
        connection.emit(.waiting)
        await rig.settle()
        #expect(rig.player.jam?.status == .waiting)
        #expect(rig.player.queuePlaylist == nil)
        #expect(rig.player.current?.id == "mine")
        connection.emit(.connected)
        await rig.settle()
        #expect(rig.player.jam?.awaitingApproval == false)
        #expect(rig.player.queuePlaylist == nil)
        rig.player.receiveJamGuest(.queue(rev: 1, entries: [entry(4, "")]))
        #expect(rig.player.queuePlaylist == nil)
    }

    @Test func savingAfterAChangeOrLeavingUsesOnlyTheJamSongsShown() async throws {
        let rig = await started().play(songs("mine", "alsoMine"))
        _ = await join(rig, entries: [entry(4, first), entry(5, ""), entry(6, second)])
        let source = try #require(rig.player.queuePlaylist)
        rig.player.receiveJamGuest(.queue(rev: 3, entries: [entry(7, second)]))
        rig.player.leaveJam()
        #expect(rig.player.current?.id == "mine")
        let card = try #require(await rig.player.saveQueueAsPlaylist(source))
        #expect(card.thumbnail == nil)
        #expect(rig.music.state.withLock(\.createdPlaylistIDs) == [[first, second]])
    }

    @Test func savingAJamLeavesOutBlockedSongsAndNeedsALookup() async throws {
        let rig = await started().play(songs("mine"))
        _ = await join(rig, entries: [entry(4, first), entry(5, second)])
        let source = try #require(rig.player.queuePlaylist)
        let key = "jam \(first) \(second)", blocked = second
        rig.music.set { $0.failing.insert(key) }
        #expect(await rig.player.saveQueueAsPlaylist(source) == nil)
        #expect(rig.music.state.withLock(\.createdPlaylistIDs).isEmpty)
        rig.settings.value.explicitFilter = .skip
        rig.music.set {
            $0.failing.remove(key)
            $0.jamTracks[blocked] = Track(id: blocked, title: "Blocked", isExplicit: true)
        }
        #expect(await rig.player.saveQueueAsPlaylist(source) != nil)
        #expect(rig.music.state.withLock(\.createdPlaylistIDs) == [[first]])
    }

    @Test func rejectsImpossibleRelayTimesAndClampsToRealLength() {
        let moving = JamState(queueRev: 0, entryID: 0, positionMs: 1_000, atRelayMs: 15_000, playing: true)
        #expect(moving.target(at: 4_999, duration: 10) == nil)
        #expect(moving.target(at: 5_000, duration: 10) == 0)
        #expect(moving.target(at: 35_000, duration: 10) == 10)
        #expect(moving.target(at: 86_415_001, duration: 0) == nil)
        #expect(moving.target(at: .min, duration: 0) == nil)
        #expect(moving.target(at: .max, duration: 0) == nil)
    }
}
