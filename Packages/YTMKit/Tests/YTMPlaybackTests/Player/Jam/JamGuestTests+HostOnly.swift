import Testing
@testable import YTMCore
@testable import YTMPlayback

extension JamGuestTests {
    private func roster(_ permissions: JamPermissions) -> JamMessage {
        .roster(members: [JamMember(slot: 0, name: "Host")], permissions: permissions)
    }

    private func shown(_ id: UInt32, _ remote: String) -> JamEntry {
        JamEntry(entryID: id, videoID: "", remoteID: remote, title: "Title", artist: "Artist", durationS: 200, isVideo: false, addedBySlot: 0)
    }

    private func expectSilent(_ rig: Rig, at location: SourceLocation = #_sourceLocation) {
        #expect(!rig.player.isPlaying && rig.player.current == nil && rig.player.queue.isEmpty, sourceLocation: location)
        #expect(rig.audio.log.last != "resume" && rig.audio.log.last?.hasPrefix("play") != true, sourceLocation: location)
    }

    @Test(arguments: [true, false])
    func hostOnlyNeverReachesTheEngineWhateverTheHostSends(playable: Bool) async throws {
        let rig = await started()
        let connection = await join(rig, permissions: [.hostOnly], entries: playable ? nil : [shown(4, first), shown(5, second)])
        let player = rig.player
        let guest = try #require(player.jamGuest)
        await follow(rig, state())
        player.setPaused(false)
        player.setPaused(false, user: false)
        player.setJamPausedHere(false)
        #expect(player.jam?.pausedHere == true)
        // The roster has to be enough by itself
        player.jam?.pausedHere = false
        player.jam?.sittingOut = false
        player.startJamSong(guest)
        await follow(rig, state(5))
        await follow(rig, state(4))
        #expect(rig.audio.played.isEmpty && rig.audio.prepares == 0 && rig.audio.warmed.isEmpty)
        #expect(!rig.music.calls.contains { $0.hasPrefix("stream") || $0.hasPrefix("premium") || $0.hasPrefix("jam") })
        #expect(rig.history.history.tracks.isEmpty && connection.received.isEmpty)
        #expect(player.jam?.sittingOut == false)
        expectSilent(rig)
    }

    @Test(arguments: [true, false])
    func soundStopsOnTheRosterOrTheQueueWhicheverIsFirst(rosterFirst: Bool) async {
        let rig = await started()
        _ = await join(rig)
        await follow(rig, state())
        #expect(rig.player.isPlaying)
        rig.player.receiveJamGuest(rosterFirst ? roster([.hostOnly]) : .queue(rev: 3, entries: [shown(4, first), shown(5, second)]))
        #expect(rig.audio.log.last == "stop")
        expectSilent(rig)
    }

    /// `cancelled` is false where only the roster stands in the way of a lookup that got through
    @Test(arguments: [true, false])
    func aLookupUnderWayWhenHostOnlyStartsPlaysNothing(cancelled: Bool) async {
        let rig = await started()
        let key = "jam \(first)"
        rig.music.set { $0.held.insert(key) }
        _ = await join(rig)
        rig.player.receiveJamGuest(state())
        await rig.settle()
        let lookup = rig.player.jamGuest?.lookup
        #expect(lookup != nil)
        if cancelled { rig.player.receiveJamGuest(roster([.hostOnly])) } else { rig.player.jam?.permissions = [.hostOnly] }
        #expect(lookup?.isCancelled == cancelled)
        rig.music.release(key)
        await lookup?.value
        await rig.settle()
        #expect(rig.audio.played.isEmpty)
        expectSilent(rig)
    }

    /// `quick` when the host turns it off again before its new queue gets out
    @Test(arguments: [true, false])
    func theEndOfHostOnlyWaitsForTheUserToPressPlay(quick: Bool) async {
        let rig = await started()
        let connection = await join(rig, permissions: [.control])
        await follow(rig, state())
        let player = rig.player
        player.receiveJamGuest(roster([.control, .hostOnly]))
        if !quick {
            player.receiveJamGuest(.queue(rev: 3, entries: [shown(4, first), shown(5, second)]))
            await follow(rig, state(rev: 3))
        }
        player.receiveJamGuest(roster([.control]))
        player.receiveJamGuest(.queue(rev: 4, entries: [entry(4, first), entry(5, second)]))
        await follow(rig, state(rev: 4))
        #expect(player.jam?.pausedHere == true && player.jam?.hostState == nil && rig.audio.played.count == 1)
        expectSilent(rig)
        player.jamGuest?.starts = JamStarts()
        player.setPaused(false)
        await player.jamGuest?.lookup?.value
        await rig.settle()
        #expect(player.isPlaying && rig.audio.played.count == 2)
        #expect(connection.received.isEmpty)
    }

    /// As when a newer roster took the place of the one that said so
    @Test func aHostOnlyQueueAloneKeepsThePhonePausedButAPrivateOneDoesNot() async {
        for remote in [first, ""] {
            let rig = await started()
            _ = await join(rig)
            await follow(rig, state())
            rig.player.receiveJamGuest(.queue(rev: 3, entries: [shown(4, remote)]))
            #expect(rig.player.jam?.pausedHere == !remote.isEmpty)
            await follow(rig, state(rev: 3))
            #expect(rig.player.jam?.sittingOut == remote.isEmpty)
            expectSilent(rig)
            rig.player.jamGuest?.starts = JamStarts()
            rig.player.receiveJamGuest(.queue(rev: 4, entries: [entry(4, first)]))
            await follow(rig, state(rev: 4))
            #expect(rig.audio.played.count == (remote.isEmpty ? 2 : 1))
        }
    }

    @Test func aPrivateSongStillSitsOutOnceHostOnlyEnds() async {
        let rig = await started()
        _ = await join(rig, permissions: [.hostOnly], entries: [shown(4, "")])
        await follow(rig, state())
        #expect(rig.player.jam?.sittingOut == false)
        rig.player.receiveJamGuest(roster([]))
        #expect(rig.player.jam?.sittingOut == true && !rig.player.isLoadingJamSong)
    }

    @Test func aSongMadePrivateDuringHostOnlySitsOutOnceItEnds() async {
        let rig = await started()
        _ = await join(rig, permissions: [.hostOnly], entries: [shown(4, first)])
        await follow(rig, state())
        rig.player.receiveJamGuest(.queue(rev: 3, entries: [shown(4, "")]))
        await follow(rig, state(rev: 3))
        rig.player.receiveJamGuest(roster([]))
        #expect(rig.player.jam?.sittingOut == true)
        rig.player.setPaused(false)
        #expect(!rig.player.isLoadingJamSong)
    }

    @Test func aPrivateSongAheadOfASharedOneStillPausesTheGuest() async {
        let rig = await started()
        _ = await join(rig, entries: [entry(4, first)])
        await follow(rig, state())
        let calls = rig.music.calls
        rig.player.receiveJamGuest(.queue(rev: 3, entries: [shown(4, ""), shown(5, second)]))
        await follow(rig, state(rev: 3))
        await follow(rig, state(5, rev: 3))
        #expect(rig.player.jam?.pausedHere == true && rig.audio.played.count == 1)
        #expect(rig.music.calls == calls)
        expectSilent(rig)
    }

    @Test func reconnectingToAHostOnlyJamStaysSilentThenPaused() async {
        let rig = await started()
        let connection = await join(rig)
        await follow(rig, state())
        func snapshot(_ permissions: JamPermissions, _ rev: UInt32, _ entries: [JamEntry]) async {
            connection.emit(.message(roster(permissions), from: 0))
            connection.emit(.message(.queue(rev: rev, entries: entries), from: 0))
            connection.emit(.message(state(rev: rev), from: 0))
            await rig.settle()
        }
        await snapshot([.hostOnly], 3, [shown(4, first)])
        connection.emit(.reconnecting)
        connection.emit(.connected)
        await snapshot([.hostOnly], 3, [shown(4, first)])
        #expect(rig.player.playsOnHost && rig.player.hostPosition == 0 && rig.audio.played.count == 1)
        expectSilent(rig)
        rig.player.jamGuest?.starts = JamStarts()
        await snapshot([], 4, [entry(4, first)])
        #expect(rig.player.jam?.pausedHere == true && rig.audio.played.count == 1)
        expectSilent(rig)
    }

    @Test func listeningCannotBringTheMusicBackAfterHostOnly() async throws {
        let rig = await started()
        _ = await join(rig)
        await follow(rig, state())
        let player = rig.player
        player.listeningSession = FakeListeningSession()
        try await player.whileListening(lost: {}) { @MainActor in
            player.receiveJamGuest(roster([.hostOnly]))
            player.receiveJamGuest(roster([]))
            player.receiveJamGuest(state())
        }
        await rig.settle()
        #expect(player.jam?.pausedHere == true && rig.audio.played.count == 1)
        expectSilent(rig)
    }

    @Test func automaticPausesInHostOnlySendAndSayNothing() async {
        let rig = await started()
        rig.settings.value.pauseAtZeroVolume = true
        let connection = await join(rig, permissions: [.control, .hostOnly], entries: [shown(4, first)])
        await follow(rig, state())
        let player = rig.player
        var toasts = player.toasts.makeAsyncIterator()
        player.outputUnplugged()
        player.volumeTurnedDown()
        #expect(!player.pauseForInterruption())
        player.setSleepTimer(.at(.now))
        await player.sleepWait?.value
        await rig.settle()
        #expect(connection.received.isEmpty)
        player.say("first")
        #expect(await toasts.next() == "first")
    }

    @Test func playAndPauseControlTheHostOnlyWithPermission() async {
        let rig = await started()
        let connection = await join(rig, permissions: [.hostOnly], entries: [shown(4, first)])
        await follow(rig, state())
        let player = rig.player
        player.togglePlayPause()
        await rig.settle()
        #expect(connection.received.isEmpty)
        player.receiveJamGuest(roster([.control, .hostOnly]))
        player.togglePlayPause()
        player.receiveJamGuest(state(playing: false))
        player.togglePlayPause()
        await rig.settle()
        #expect(connection.received == [.pause, .play].map { .request(entryID: 4, action: $0) })
        expectSilent(rig)
    }

    @Test func theSheetsOwnPauseNeverReachesTheHostOrPlaysHere() async {
        let rig = await started()
        let connection = await join(rig, permissions: [.control, .hostOnly], entries: [shown(4, first)])
        await follow(rig, state())
        for paused in [false, true, false] { rig.player.setJamPausedHere(paused) }
        await rig.settle()
        #expect(connection.received.isEmpty && rig.player.jam?.pausedHere == true)
        expectSilent(rig)
    }

    @Test func nothingIsAskedOfTheHostUntilItsPlayheadIsKnown() async {
        let rig = await started()
        let rows = [shown(4, first), shown(5, second)]
        let connection = await join(rig, permissions: [.control, .hostOnly], entries: rows)
        await follow(rig, state(ms: 60_000))
        connection.emit(.reconnecting)
        connection.emit(.connected)
        connection.emit(.message(.queue(rev: 2, entries: rows), from: 0))
        await rig.settle()
        let player = rig.player
        #expect(player.playsOnHost && player.hostPosition == nil && player.jam?.entryID == 4)
        player.togglePlayPause()
        player.skip(by: 30)
        player.skip(by: -15)
        player.seek(to: 5)
        player.next()
        await rig.settle()
        #expect(connection.received.isEmpty)
        await follow(rig, state(ms: 60_000))
        player.togglePlayPause()
        player.skip(by: 30)
        await rig.settle()
        #expect(connection.received == [.pause, .seek(ms: 90_000)].map { .request(entryID: 4, action: $0) })
    }

    @Test func aHostOnlyQueueAheadOfItsRosterIsEnough() async {
        let rig = await started()
        let connection = await join(rig, permissions: [.control])
        await follow(rig, state())
        let player = rig.player
        player.receiveJamGuest(.queue(rev: 3, entries: [shown(4, ""), shown(5, second)]))
        await follow(rig, state(rev: 3))
        #expect(player.playsOnHost && player.jam?.hostState?.queueRev == 3 && player.jam?.sittingOut == false)
        player.setJamPausedHere(false)
        #expect(player.jam?.pausedHere == true)
        player.togglePlayPause()
        await rig.settle()
        #expect(connection.received == [.request(entryID: 4, action: .pause)])
        player.jamGuest?.starts = JamStarts()
        player.receiveJamGuest(.queue(rev: 4, entries: [entry(4, first), entry(5, second)]))
        await follow(rig, state(rev: 4))
        #expect(!player.playsOnHost && player.jam?.hostState == nil)
        #expect(player.jam?.pausedHere == true && rig.audio.played.count == 1)
        expectSilent(rig)
    }

    @Test func headphoneAndCarCommandsReachTheHostOnlyWhenThisPhonePlaysToo() async {
        let commands: [@MainActor (PlayerController) -> Void] = [
            { $0.setPaused(true) }, { $0.togglePlayPause() }, { $0.next() }, { $0.previous() }, { $0.seek(to: 5) }, { $0.skip(by: 15) },
        ]
        for hostOnly in [true, false] {
            let rig = await started()
            let connection = await join(rig, permissions: hostOnly ? [.control, .hostOnly] : [.control])
            await follow(rig, state())
            for command in commands { NowPlayingCenter.obey(rig.player, command) }
            await rig.settle()
            #expect(connection.received.count == (hostOnly ? 0 : commands.count))
        }
    }

    @Test func theHostsPlayheadIsFollowedAndSkippedFrom() async {
        let rig = await started()
        let connection = await join(rig, permissions: [.control, .hostOnly], entries: [shown(4, first)])
        #expect(rig.player.playsOnHost && rig.player.hostPosition == nil)
        await follow(rig, state(ms: 12_000))
        connection.now += 3_000
        #expect(rig.player.hostPosition == 15 && rig.player.jam?.entry?.title == "Title")
        rig.player.skip(by: 10)
        await rig.settle()
        #expect(connection.received == [.request(entryID: 4, action: .seek(ms: 25_000))])
        connection.now += 1_000_000
        #expect(rig.player.hostPosition == 200)
        connection.emit(.hostAway)
        await rig.settle()
        #expect(rig.player.hostPosition == nil)
    }

    @Test func hostOnlySongsStillHaveArtworkAndCanBeSaved() async {
        let rig = await started()
        let a = first, image = "https://i.ytimg.com/vi/\(first)/mqdefault.jpg"
        rig.music.set { $0.jamTracks[a] = Track(id: a, title: "Song", thumbnail: image) }
        let rows = [shown(4, first), shown(5, ""), shown(6, second)]
        _ = await join(rig, permissions: [.hostOnly], entries: rows)
        await follow(rig, state())
        await rig.player.loadJamArtwork()
        #expect(rig.player.jam?.thumbnail(for: rows[0]) == image && rig.player.jam?.thumbnail(for: rows[1]) == nil)
        guard case .jam(let ids) = rig.player.queuePlaylist else {
            Issue.record("Nothing to save")
            return
        }
        #expect(ids == [first, second])
        expectSilent(rig)
    }

    @Test func editsAreSentOnlyToAHostThatAllowsThem() async {
        let rig = await started()
        let connection = await join(rig, permissions: [.add, .control, .hostOnly])
        await follow(rig, state())
        rig.player.moveJamSong(5, after: 4)
        rig.player.removeJamSong(5)
        await rig.settle()
        #expect(connection.received.isEmpty)
        rig.player.receiveJamGuest(roster([.edit]))
        rig.player.moveJamSong(5, after: 4)
        rig.player.removeJamSong(5)
        await rig.settle()
        let actions: [JamAction] = [.move(entryID: 5, afterEntryID: 4), .remove(entryID: 5)]
        #expect(connection.received == actions.map { .request(entryID: 4, action: $0) })
    }

    @Test func onlySongsStillToComeAreMovedOrRemoved() async {
        let rig = await started()
        let rows = [shown(4, first), shown(5, second), shown(6, ""), shown(7, "")]
        let connection = await join(rig, permissions: [.edit, .hostOnly], entries: rows)
        await follow(rig, state(5))
        let player = rig.player
        for gone: UInt32 in [4, 5, 9] {
            player.removeJamSong(gone)
            player.moveJamSong(gone, after: 6)
        }
        for anchor: UInt32 in [4, 9] { player.moveJamSong(7, after: anchor) }
        await rig.settle()
        #expect(connection.received.isEmpty)
        player.moveJamSong(7, after: 5)
        player.moveJamSong(6, after: 7)
        player.removeJamSong(6)
        await rig.settle()
        let actions: [JamAction] = [.move(entryID: 7, afterEntryID: 5), .move(entryID: 6, afterEntryID: 7), .remove(entryID: 6)]
        #expect(connection.received == actions.map { .request(entryID: 5, action: $0) })
    }
}
