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

    @Test func revokingEditStopsARequestAlreadyOnItsWay() async {
        let (rig, link) = await editing()
        link.emit(.message(.request(entryID: 0, action: .remove(entryID: 3)), from: 1))
        rig.player.setJamPermission(.edit, allowed: false)
        await rig.settle()
        #expect(refusals(link) == [.permission] && rig.player.queue.count == 4)
    }

    @Test func guestsShareTwentySongChangesAMinuteAndRefusedOnesAreFree() async {
        let rig = await started().play(songs(first))
        let link = await hosting(rig)
        let other = JamMember(slot: 2, name: "Bo")
        link.emit(.knock(other))
        await rig.settle()
        rig.player.decideJamRequest(2, approve: true)
        link.emit(.joined(other))
        rig.player.setJamPermission(.control, allowed: true)
        await rig.settle()
        for _ in 0..<21 {
            await request(.next, via: link, rig: rig)
            await request(.next, via: link, rig: rig, against: 9)
        }
        #expect(!refusals(link).contains(.limit) && refusals(link).count == 42)
        for index in 0..<20 {
            link.emit(.message(.request(entryID: 0, action: .previous), from: UInt8(index % 2 + 1)))
            await rig.settle()
        }
        #expect(refusals(link).count == 42)
        await request(.previous, via: link, rig: rig)
        await request(.jump(entryID: 0), via: link, rig: rig)
        #expect(refusals(link).suffix(2) == [.limit, .limit])
        rig.player.previous()
        await request(.pause, via: link, rig: rig)
        #expect(refusals(link).count == 44 && !rig.player.isPlaying)
    }

    @Test func guestsShareTwentyEditsAMinuteApartFromSkips() async {
        let (rig, link) = await editing()
        rig.player.setJamPermission(.control, allowed: true)
        for index in 0..<20 {
            await request(.move(entryID: index % 2 == 0 ? 2 : 1, afterEntryID: 0), via: link, rig: rig)
            await request(.remove(entryID: 9), via: link, rig: rig)
        }
        #expect(refusals(link) == Array(repeating: .stale, count: 20))
        let before = rig.player.queue.entries.map(\.id)
        await request(.move(entryID: 3, afterEntryID: 0), via: link, rig: rig)
        await request(.remove(entryID: 3), via: link, rig: rig)
        #expect(refusals(link).suffix(2) == [.limit, .limit])
        #expect(rig.player.queue.entries.map(\.id) == before)
        await request(.next, via: link, rig: rig)
        #expect(refusals(link).count == 22 && rig.player.queue.currentIndex == 1)
    }
}
