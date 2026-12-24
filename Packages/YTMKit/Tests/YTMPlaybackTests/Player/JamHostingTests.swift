import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct JamHostingTests {
    private let invite = JamInvite(hostKey: Data(repeating: 44, count: 32))
    private let guest = JamMember(slot: 1, name: "Ada")
    private let first = "ABCDEFGHIJK"
    private let second = "LMNOPQRSTUV"

    private func hosting(_ rig: Rig) async -> FakeJam {
        let link = FakeJam()
        rig.player.connectJam(link, hosting: "Host")
        link.emit(.hosting(invite))
        link.emit(.knock(guest))
        await rig.settle()
        #expect(rig.player.jam?.pending == [guest])
        #expect(link.received.isEmpty)
        rig.player.decideJamRequest(1, approve: true)
        link.emit(.joined(guest))
        await rig.settle()
        #expect(rig.player.jam?.members.last == guest)
        #expect(link.controls == ["approve 1"])
        return link
    }

    private func request(_ action: JamAction, via link: FakeJam, rig: Rig, against entry: UInt32 = 0) async {
        link.emit(.message(.request(entryID: entry, action: action), from: 1))
        await rig.settle()
    }

    @Test func noInviteOrLoopChangeUntilTheRelayAccepts() async {
        let rig = await started().play(songs(first))
        rig.player.setLoop(start: 2, end: 10)
        let link = FakeJam()
        rig.player.connectJam(link, hosting: "Host")
        #expect(rig.player.jam?.invite == nil)
        link.emit(.closed(.unavailable))
        await rig.settle()
        #expect(rig.player.loop == 2...10)
        #expect(rig.player.isPlaying && rig.player.jam == nil)
        let active = await hosting(rig)
        #expect(rig.player.jam?.localSlot == 0)
        rig.player.setJamPausedHere(true)
        #expect(rig.player.isPlaying && rig.player.jam?.pausedHere == false)
        #expect(rig.player.loop == nil)
        #expect(rig.player.jam?.invite == invite)
        #expect(active.received.count == 3)
    }

    @Test func anUnapprovedSlotCannotJoinOrControlPlaybackEvenIfTheRelayClaimsItDid() async {
        let rig = await started().play(songs(first, second))
        let link = FakeJam()
        rig.player.connectJam(link, hosting: "Host")
        link.emit(.hosting(invite))
        link.emit(.knock(guest))
        await rig.settle()
        rig.player.setJamPermission(.control, allowed: true)
        rig.player.setJamLocked(true)
        link.emit(.joined(guest))
        await request(.pause, via: link, rig: rig)
        await request(.add(videoID: second, next: true), via: link, rig: rig)
        #expect(link.controls == ["lock true"])
        #expect(rig.player.jam?.pending.isEmpty == true)
        #expect(rig.player.jam?.members.map(\.slot) == [0])
        #expect(link.received.isEmpty)
        #expect(rig.player.isPlaying && rig.player.queue.count == 2)
    }

    @Test func rosterThenQueueThenStateAndOnlyChanges() async throws {
        let rig = await started().play(songs(first, second))
        let link = await hosting(rig)
        let initial = link.received
        try #require(initial.count == 3)
        guard case .roster(let members, let permissions, _) = initial[0],
              case .queue(let rev, let queue) = initial[1],
              case .state(let state) = initial[2] else {
            Issue.record("Wrong order for a join")
            return
        }
        #expect(members.map(\.slot) == [0, 1])
        #expect(permissions == [.add])
        #expect(queue.map(\.videoID) == [first, second])
        #expect(state.playing && state.entryID == 0 && state.queueRev == rev)
        link.now += 1_000
        rig.audio.currentTime = 1
        rig.player.publishPlayback()
        try await Task.sleep(for: .milliseconds(90))
        #expect(link.received == initial)
        rig.player.setPaused(true)
        rig.player.seek(to: 17)
        rig.player.seek(to: 19)
        await until { link.received.count > 3 }
        // Long enough for a second message, had the three changes not gone out as one
        try await Task.sleep(for: .milliseconds(100))
        #expect(link.received.count == 4)
        guard case .state(let latest) = link.received.last else {
            Issue.record("Missing pause")
            return
        }
        #expect(!latest.playing && latest.positionMs == 19_000)
        rig.player.leaveJam()
    }

    @Test func privateTracksSendNeitherMetadataNorIDs() async {
        let rig = await started().play([
            song(first), Track(id: second, title: "Private", duration: 432, isVideo: true, isUpload: true),
            Track(id: "xxxxxxxxxxx", title: "Podcast", episode: "Monday"),
        ])
        let link = await hosting(rig)
        guard case .queue(_, let items) = link.received.dropFirst().first else {
            Issue.record("Missing queue")
            return
        }
        #expect(items.count == 3)
        #expect(items.dropFirst().allSatisfy { $0.videoID.isEmpty && $0.title.isEmpty && $0.artist.isEmpty })
        #expect(items.dropFirst().allSatisfy { $0.durationS == 0 && !$0.isVideo })
    }

    @Test func staleCommandsCannotSkipTwiceOrResumeAfterUnplug() async {
        let rig = await started().play(songs(first, second, "xxxxxxxxxxx"))
        rig.settings.value.pauseOnUnplug = true
        let link = await hosting(rig)
        await request(.next, via: link, rig: rig)
        #expect(rig.player.current?.id == first && link.received.contains(.refused(.permission)))
        rig.player.setJamPermission(.control, allowed: true)
        await request(.next, via: link, rig: rig)
        await rig.soundStarts()
        await request(.next, via: link, rig: rig)
        #expect(rig.player.current?.id == second && link.received.contains(.refused(.stale)))
        await request(.seek(ms: 86_400_000), via: link, rig: rig, against: 1)
        #expect((rig.audio.seeks.last ?? 999) <= 200)
        rig.player.outputUnplugged()
        await request(.play, via: link, rig: rig, against: 1)
        await request(.jump(entryID: 2), via: link, rig: rig, against: 1)
        #expect(!rig.player.isPlaying && rig.player.current?.id == second)
        rig.player.setPaused(false)
        #expect(rig.player.isPlaying)
    }

    @Test func anAutomaticResumeGivesGuestsControlAndPlaysTheNextSong() async {
        let rig = await started().play(songs(first, second))
        let link = await hosting(rig)
        rig.player.setJamPermission(.control, allowed: true)
        rig.player.setPaused(true, user: false)
        rig.player.setPaused(false, user: false)
        await request(.seek(ms: 5_000), via: link, rig: rig)
        #expect(!link.received.contains(.refused(.permission)))
        rig.player.next(user: false)
        await rig.settle()
        #expect(rig.player.current?.id == second && rig.player.isPlaying)
    }

    @Test func guestsSeeNoNextSongWhileTheHostWontMoveOn() async throws {
        let rig = await started().play(songs(first, second))
        let link = await hosting(rig)
        func expectWindow(_ expected: [String], at location: SourceLocation = #_sourceLocation) async throws {
            var window: [String]? {
                link.received.compactMap { message -> [String]? in
                    guard case .queue(_, let entries) = message else { return nil }
                    return entries.map(\.videoID)
                }.last
            }
            await until { window == expected }
            #expect(window == expected, sourceLocation: location)
        }
        rig.player.setRepeat(.one)
        try await expectWindow([first])
        rig.player.setRepeat(.off)
        try await expectWindow([first, second])
        rig.player.setSleepTimer(.endOfSong)
        try await expectWindow([first])
        rig.player.stop()
        rig.player.setSleepTimer(nil)
        try await expectWindow([first, second])
    }

    @Test func aGuestCannotCancelTheHostsSleepFade() async {
        let rig = await started().play(songs(first, second))
        let link = await hosting(rig)
        rig.player.setJamPermission(.control, allowed: true)
        rig.player.setSleepTimer(.at(.now.addingTimeInterval(20)))
        await rig.yieldToTasks()
        #expect(rig.audio.fade < 1)
        for action in [JamAction.pause, .play, .next] {
            link.emit(.message(.request(entryID: 0, action: action), from: 1))
            await rig.yieldToTasks()
        }
        #expect(rig.player.current?.id == second)
        #expect(rig.player.sleepTimer != nil && rig.audio.fade < 1)
        rig.player.previous()
        #expect(rig.player.sleepTimer == nil && rig.audio.fade == 1)
    }

    @Test func unpluggingWhileTheHostsNextLoadsKeepsItPaused() async {
        let rig = await started().play(songs(first))
        _ = await hosting(rig)
        rig.settings.value.pauseOnUnplug = true
        let key = "radio " + first
        let radio = songs(second)
        rig.music.set {
            $0.held.insert(key)
            $0.anyRadio = radio
        }
        rig.player.next()
        await rig.yieldToTasks()
        rig.player.outputUnplugged()
        rig.music.release(key)
        await rig.settle()
        #expect(rig.player.current?.id == second && !rig.player.isPlaying)
        #expect(rig.player.jamLink?.requiresLocalResume == true)
    }

    @Test func onlyTheHostCanSkipIntoANewRadio() async {
        let rig = await started().play(songs(first))
        let link = await hosting(rig)
        let radio = songs(second)
        rig.music.set { $0.anyRadio = radio }
        rig.player.setJamPermission(.control, allowed: true)
        await request(.next, via: link, rig: rig)
        #expect(link.received.contains(.refused(.unavailable)))
        #expect(!rig.music.calls.contains("radio " + first))
        #expect(rig.player.current?.id == first)
        rig.player.next()
        await rig.settle()
        #expect(rig.player.current?.id == second)
    }

    @Test func aGuestSkipCannotRestartTheHostWhenAPendingRadioArrives() async {
        let rig = await started().play(songs(first))
        let link = await hosting(rig)
        rig.settings.value.pauseOnUnplug = true
        rig.player.setJamPermission(.control, allowed: true)
        let key = "radio " + first
        let radio = songs(second)
        rig.music.set {
            $0.held.insert(key)
            $0.anyRadio = radio
        }
        rig.player.extendWithRadioIfEnding(at: 170)
        link.emit(.message(.request(entryID: 0, action: .next), from: 1))
        await rig.yieldToTasks()
        #expect(link.received.contains(.refused(.unavailable)))
        rig.player.outputUnplugged()
        rig.music.release(key)
        await rig.settle()
        #expect(rig.player.queue.peekNext(repeat: .off)?.id == second)
        #expect(rig.player.current?.id == first && !rig.player.isPlaying)
    }

    @Test func lateLookupCannotBypassRemovalOrRevocation() async {
        for remove in [false, true] {
            let rig = await started().play(songs(first))
            let link = await hosting(rig)
            rig.music.set { $0.held.insert("jam LMNOPQRSTUV") }
            await request(.add(videoID: second, next: true), via: link, rig: rig)
            let pending = rig.player.jamLink?.lookups[1]
            #expect(pending != nil)
            if remove {
                rig.player.removeJamGuest(1)
            } else {
                rig.player.setJamPermission(.add, allowed: false)
            }
            rig.music.release("jam " + second)
            await pending?.value
            await rig.settle()
            #expect(rig.player.queue.count == 1)
            if remove { #expect(link.controls.contains("remove 1")) }
        }
    }

    @Test func filtersRejectSubstitutionsUploadsExplicitAndBlockedTracks() async {
        let rig = await started().play(songs(first))
        let link = await hosting(rig)
        rig.settings.value.explicitFilter = .skip
        rig.settings.value.blockAI = true
        rig.settings.value.blockedArtists = [ArtistRef(id: "UCblock", name: "Blocked")]
        for track in [
            song(first), Track(id: second, title: "", isUpload: true), Track(id: second, title: "", isExplicit: true),
            Track(id: second, title: "", artists: [ArtistRef(id: "UCblock", name: "Blocked")]), song(second),
        ] {
            rig.music.set {
                $0.jamTracks["LMNOPQRSTUV"] = track
                $0.aiTagged = track.title.hasPrefix("Song") ? ["LMNOPQRSTUV"] : []
            }
            await request(.add(videoID: second, next: false), via: link, rig: rig)
            await rig.player.jamLink?.lookups[1]?.value
        }
        await rig.settle()
        #expect(link.received.filter { $0 == .refused(.unavailable) }.count == 5)
        #expect(rig.player.queue.count == 1)
    }

    @Test func guestAdditionDoesNotStartAudioOrReachYouTubeHistory() async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        _ = await started(rig)
        rig.settings.value.youtubeHistory = true
        let link = await hosting(rig)
        await request(.add(videoID: second, next: false), via: link, rig: rig)
        await rig.player.jamLink?.lookups[1]?.value
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.player.current?.id == second && rig.audio.played.isEmpty)
        #expect(!rig.player.reportsToYouTube)
        rig.player.leaveJam()
        #expect(!rig.player.reportsToYouTube)
        let snapshot = SessionSnapshot(rig.player.queue, position: 0, duration: 200)
        let restored = Rig()
        _ = restored.player.restoreSession(snapshot)
        #expect(restored.player.guestAddedSong)
    }
}
