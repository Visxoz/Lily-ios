import Testing
@testable import YTMCore
@testable import YTMPlayback

extension JamHostingTests {
    private func queues(_ link: FakeJam) -> [[JamEntry]] {
        link.received.compactMap { message in
            guard case .queue(_, let entries) = message else { return nil }
            return entries
        }
    }

    private func refusals(_ link: FakeJam) -> [JamRefusal] {
        link.received.compactMap { message in
            guard case .refused(let reason) = message else { return nil }
            return reason
        }
    }

    /// Four songs with entry IDs from 0, the first playing
    private func editing() async -> (rig: Rig, link: FakeJam) {
        let rig = await started().play(songs("a", "b", "c", "d"))
        let link = await hosting(rig)
        rig.player.setJamPermission(.edit, allowed: true)
        return (rig, link)
    }

    @Test func hostOnlySendsNoPlayableIDAndNothingOfPrivateSongs() async throws {
        let rig = await started()
        try await addFile("xxxxxxxxxxx", to: rig)
        await rig.play([song(first), Track(id: second, title: "Private", isUpload: true), song("xxxxxxxxxxx")])
        let link = await hosting(rig)
        let before = queues(link).count
        rig.player.setJamPermission(.hostOnly, allowed: true)
        await rig.settle()
        await request(.resync, via: link, rig: rig)
        let sent = queues(link).dropFirst(before)
        #expect(sent.count == 2)
        for entries in sent {
            #expect(entries.map(\.videoID) == ["", "", ""])
            #expect(entries.map(\.remoteID) == [first, "", ""])
            #expect(entries.map(\.title.isEmpty) == [false, true, true])
        }
    }

    @Test func togglingHostOnlyMidSongRepublishesAtOnceAndGrantsNothingElse() async {
        let rig = await started().play(songs(first, second))
        let link = await hosting(rig)
        rig.audio.currentTime = 42
        for on in [true, false] {
            let before = link.received.count
            rig.player.setJamPermission(.hostOnly, allowed: on)
            await rig.yieldToTasks()
            let sent = link.received.dropFirst(before)
            #expect(sent.count == 3)
            guard case .roster(_, let permissions, _) = sent.first, case .queue(let rev, let entries) = sent.dropFirst().first,
                  case .state(let state) = sent.last else {
                Issue.record("Wrong order")
                return
            }
            #expect(permissions == (on ? [.add, .hostOnly] : [.add]))
            #expect(entries.map(\.videoID) == (on ? ["", ""] : [first, second]))
            #expect(state.queueRev == rev && state.positionMs == 42_000 && state.playing)
        }
        #expect(rig.player.isPlaying && rig.audio.played.count == 1)
    }

    @Test func guestsEditOnlyWithPermission() async {
        let (rig, link) = await editing()
        await request(.move(entryID: 3, afterEntryID: 0), via: link, rig: rig)
        #expect(rig.player.queue.entries.map(\.id) == [0, 3, 1, 2])
        await request(.remove(entryID: 1), via: link, rig: rig)
        #expect(rig.player.queue.entries.map(\.id) == [0, 3, 2])
        #expect(refusals(link).isEmpty)
        rig.player.setJamPermission(.edit, allowed: false)
        await request(.move(entryID: 2, afterEntryID: 0), via: link, rig: rig)
        await request(.remove(entryID: 2), via: link, rig: rig)
        #expect(refusals(link) == [.permission, .permission])
        #expect(rig.player.queue.entries.map(\.id) == [0, 3, 2] && rig.player.current?.id == "a")
    }

    @Test func editsAreRefusedOnceTheQueueItselfHasChanged() async {
        // Straight into the queue, so the window guests saw stays as it was
        let changes: [@MainActor (inout Queue<Track>) -> Void] = [
            { $0.removeMany([2]) },
            { $0.move(fromOffsets: [2], toOffset: 0) },
            { $0.jump(to: 2) },
        ]
        for change in changes {
            let (rig, link) = await editing()
            change(&rig.player.queue)
            let before = rig.player.queue.entries.map(\.id)
            await request(.remove(entryID: 2), via: link, rig: rig)
            await request(.move(entryID: 2, afterEntryID: 3), via: link, rig: rig)
            await request(.move(entryID: 3, afterEntryID: 2), via: link, rig: rig)
            #expect(refusals(link).prefix(2) == [.stale, .stale])
            // Right after the song now playing is fine, after one gone or already played isn't
            #expect(refusals(link).count == (rig.player.queue.currentIndex == 2 ? 2 : 3))
            #expect(rig.player.queue.entries.map(\.id) == before)
        }
    }

    @Test func editsAreRefusedWhenGuestsWereSentOnlyTheSongPlaying() async {
        let (rig, link) = await editing()
        rig.player.setRepeat(.one)
        await until { rig.player.jamLink?.publishing.isPending == false }
        await rig.settle()
        #expect(queues(link).last?.map(\.entryID) == [0])
        await request(.move(entryID: 2, afterEntryID: 0), via: link, rig: rig)
        await request(.remove(entryID: 1), via: link, rig: rig)
        #expect(refusals(link) == [.stale, .stale])
        #expect(rig.player.queue.entries.map(\.id) == [0, 1, 2, 3])
    }

    @Test func editsStillApplyWhileOnlyTheHostMayResumeAndStartNothing() async {
        let (rig, link) = await editing()
        rig.player.setJamPermission(.control, allowed: true)
        rig.player.outputUnplugged()
        #expect(rig.player.jamLink?.requiresLocalResume == true && !rig.player.isPlaying)
        await request(.play, via: link, rig: rig)
        #expect(refusals(link) == [.permission])
        await request(.move(entryID: 3, afterEntryID: 0), via: link, rig: rig)
        await request(.remove(entryID: 1), via: link, rig: rig)
        #expect(refusals(link).count == 1 && rig.player.queue.entries.map(\.id) == [0, 3, 2])
        #expect(!rig.player.isPlaying && rig.player.jamLink?.requiresLocalResume == true)
    }

    @Test func hostOnlySwitchedOnWithNobodyThereSendsALaterGuestNoPlayableID() async {
        let rig = await started().play(songs(first, second))
        let link = await hosting(rig)
        link.emit(.away(1))
        await rig.settle()
        let before = link.received.count
        rig.player.setJamPermission(.hostOnly, allowed: true)
        await rig.settle()
        #expect(link.received.count == before)
        link.emit(.joined(guest))
        await rig.settle()
        let sent = link.received.dropFirst(before)
        guard case .roster(_, let permissions, _) = sent.first, case .queue(_, let entries) = sent.dropFirst().first else {
            Issue.record("Wrong order")
            return
        }
        #expect(sent.count == 3 && permissions.contains(.hostOnly))
        #expect(entries.map(\.videoID) == ["", ""] && entries.map(\.remoteID) == [first, second])
    }

    @Test func revokingEditStopsARequestAlreadyOnItsWay() async {
        let (rig, link) = await editing()
        link.emit(.message(.request(entryID: 0, action: .remove(entryID: 3)), from: 1))
        rig.player.setJamPermission(.edit, allowed: false)
        await rig.settle()
        #expect(refusals(link) == [.permission] && rig.player.queue.count == 4)
    }

    /// Ten song changes and four edits are one guest's share
    private func times(_ count: Int, _ action: JamAction, via link: FakeJam, rig: Rig, against entry: UInt32 = 0) async {
        for _ in 0..<count { await request(action, via: link, rig: rig, against: entry) }
    }

    @Test func skipsAtTheLimitAreRefusedForThatGuestOnlyAndRefusedOnesAreFree() async {
        let rig = await started().play(songs(first))
        let link = await hosting(rig)
        let other = JamMember(slot: 2, name: "Bo")
        link.emit(.knock(other))
        await rig.settle()
        rig.player.decideJamRequest(2, approve: true)
        link.emit(.joined(other))
        rig.player.setJamPermission(.control, allowed: true)
        await rig.settle()
        await times(11, .next, via: link, rig: rig)
        await times(11, .next, via: link, rig: rig, against: 9)
        #expect(refusals(link) == Array(repeating: .unavailable, count: 11) + Array(repeating: .stale, count: 11))
        await times(10, .previous, via: link, rig: rig)
        #expect(refusals(link).count == 22)
        rig.player.addToQueue([song(second)])
        for action in [JamAction.next, .previous, .jump(entryID: 0)] { await request(action, via: link, rig: rig) }
        #expect(refusals(link).suffix(3) == [.limit, .limit, .limit] && rig.player.current?.id == first)
        link.emit(.message(.request(entryID: 0, action: .next), from: 2))
        await rig.settle()
        #expect(refusals(link).count == 25 && rig.player.current?.id == second)
    }

    @Test func onlyASeekToTheEndCountsAsASongChange() async {
        let rig = await started().play(songs(first))
        let link = await hosting(rig)
        rig.player.setJamPermission(.control, allowed: true)
        await times(15, .seek(ms: 194_000), via: link, rig: rig)
        await times(9, .seek(ms: 194_001), via: link, rig: rig)
        await request(.seek(ms: 86_400_000), via: link, rig: rig)
        #expect(refusals(link).isEmpty && rig.audio.seeks.count == 25)
        await request(.seek(ms: 199_000), via: link, rig: rig)
        await request(.previous, via: link, rig: rig)
        #expect(refusals(link) == [.limit, .limit] && rig.audio.seeks.count == 25)
        await request(.seek(ms: 30_000), via: link, rig: rig)
        #expect(refusals(link).count == 2 && rig.audio.seeks.last == 30)
    }

    @Test func anySeekCountsWhileTheLengthIsUnknown() async {
        let rig = await started().play(songs(first))
        let link = await hosting(rig)
        rig.player.setJamPermission(.control, allowed: true)
        rig.player.playback.duration = 0
        await times(10, .seek(ms: 30_000), via: link, rig: rig)
        #expect(refusals(link).isEmpty)
        await request(.seek(ms: 30_000), via: link, rig: rig)
        #expect(refusals(link) == [.limit])
    }

    @Test func aSeekIntoAnEndingTheHostSkipsCountsAsASongChange() async {
        let rig = await started()
        let id = first
        rig.music.set { $0.segments[id] = [SkipSegment(category: .musicOfftopic, start: 180, end: 200, length: nil)] }
        await rig.play([song(first, video: true)])
        let link = await hosting(rig)
        rig.player.setJamPermission(.control, allowed: true)
        #expect(rig.player.segments.count == 1)
        await times(11, .seek(ms: 174_000), via: link, rig: rig)
        await times(10, .seek(ms: 175_000), via: link, rig: rig)
        #expect(refusals(link).isEmpty)
        await request(.seek(ms: 175_000), via: link, rig: rig)
        await request(.seek(ms: 185_000), via: link, rig: rig)
        #expect(refusals(link) == [.limit, .limit])
    }

    @Test func aPrivateSongPlayingHostOnlySharesNothingOfItself() async throws {
        let rig = await started()
        try await addFile(first, to: rig)
        await rig.play([song(first), song(second)])
        let link = await hosting(rig)
        rig.player.setJamPermission(.hostOnly, allowed: true)
        await rig.settle()
        let window = queues(link).last
        #expect(window?.map(\.videoID) == ["", ""] && window?.map(\.remoteID) == ["", second])
        #expect(window?.first?.title.isEmpty == true && window?.first?.durationS == 0)
    }

    @Test func editsAreLimitedApartFromSkipsAndOnlyRealOnesCount() async {
        let (rig, link) = await editing()
        rig.player.setJamPermission(.control, allowed: true)
        await times(5, .move(entryID: 1, afterEntryID: 0), via: link, rig: rig)
        #expect(refusals(link).isEmpty)
        // Gone from the queue but still in the window, so only the second look refuses it
        rig.player.queue.removeMany([3])
        await times(5, .remove(entryID: 3), via: link, rig: rig)
        #expect(refusals(link) == Array(repeating: .stale, count: 5))
        for index in 0..<4 {
            await request(.move(entryID: index % 2 == 0 ? 2 : 1, afterEntryID: 0), via: link, rig: rig)
        }
        #expect(refusals(link).count == 5)
        await request(.move(entryID: 2, afterEntryID: 0), via: link, rig: rig)
        await request(.remove(entryID: 2), via: link, rig: rig)
        #expect(refusals(link).suffix(2) == [.limit, .limit])
        #expect(rig.player.queue.entries.map(\.id) == [0, 1, 2])
        await request(.next, via: link, rig: rig)
        #expect(refusals(link).count == 7 && rig.player.queue.currentIndex == 1)
    }

    @Test func aPublishWaitingWhenHostOnlyStartsSendsNoPlayableID() async throws {
        let rig = await started().play(songs(first, second))
        let link = await hosting(rig)
        rig.player.addToQueue([song("xxxxxxxxxxx")])
        #expect(rig.player.jamLink?.publishing.isPending == true)
        let before = queues(link).count
        rig.player.setJamPermission(.hostOnly, allowed: true)
        await until { rig.player.jamLink?.publishing.isPending == false }
        await rig.settle()
        let sent = queues(link).dropFirst(before)
        #expect(sent.last?.map(\.remoteID) == [first, "xxxxxxxxxxx", second])
        #expect(sent.joined().allSatisfy { $0.videoID.isEmpty })
    }
}
