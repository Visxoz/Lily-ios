import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

extension PlayerControllerTests {
    @Test(arguments: [false, true])
    func backgroundingAnUntouchedRestoreLeavesTheSessionAlone(withStream: Bool) async throws {
        let rig = Rig()
        var queue = Queue<Track>(seed: 1)
        queue.set(items: (0..<SessionSnapshot.limit).map { song(String($0)) }, start: 12, shuffle: false)
        queue.mark(recommended: [15], queued: [13], suggested: [14])
        var session = try #require(SessionSnapshot(queue, position: 42, duration: 200))
        if withStream {
            session.stream = .init(stream: FakeMusic.stream("12"), resolved: .now.addingTimeInterval(-60), quality: .high)
        }
        let savedAt = Date(timeIntervalSince1970: 1_600_000_000)
        rig.store.save(session, to: .session, modifiedAt: savedAt)
        await rig.player.start()
        #expect(rig.player.current?.id == "12" && !rig.player.isPlaying)
        rig.player.persistSession()
        rig.player.persistSession()
        #expect(rig.store.modifiedAt(.session) == savedAt)

        rig.player.seek(to: 75)
        rig.player.persistSession()
        let moved = try #require(await SessionSnapshot.load(from: rig.store))
        #expect(moved.position == 75 && moved.suggested == [14])
        #expect((moved.stream != nil) == withStream)
        rig.player.playNext(songs("next"))
        rig.player.persistSession()
        let edited = try #require(await SessionSnapshot.load(from: rig.store))
        #expect(edited.queue[13].id == "next")

        if withStream {
            rig.settings.value.quality = .low
            rig.player.apply(rig.settings.value)
            rig.player.persistSession()
            let changed = try #require(await SessionSnapshot.load(from: rig.store))
            #expect(changed.stream == nil && changed.position == 75)
        }
    }

    @Test func aRestoredSessionStillSavesCorrectionsToThePlaceAndLength() async throws {
        // A long track's place is an episode's, but an older session, without a batch, holds it itself
        let sessions: [(seconds: Int, batch: UUID?, place: Double)] = [(200, nil, 42), (3600, UUID(), 0), (3600, nil, 42)]
        for (seconds, batch, place) in sessions {
            let rig = Rig()
            var queue = Queue<Track>(seed: 1)
            queue.set(items: [song("a", seconds: seconds)], start: 0, shuffle: false)
            // The short song's length has changed. The long one has no saved episode place.
            var session = try #require(SessionSnapshot(queue, position: 42, duration: seconds == 200 ? 180 : 3600))
            session.batch = batch
            rig.store.save(session, to: .session)
            await rig.player.start()
            rig.player.persistSession()
            let written = try #require(await SessionSnapshot.load(from: rig.store))
            #expect(written.duration == Double(seconds))
            #expect(written.position == place)
        }
    }

    @Test func restoringStillTidiesOldQueueMarks() async throws {
        let rig = Rig()
        var queue = Queue<Track>(seed: 1)
        queue.set(items: songs("a", "b"), start: 0, shuffle: false)
        var session = try #require(SessionSnapshot(queue, position: 42, duration: 200))
        session.recommended = [1, 1, 2]
        session.suggested = [-1, 1]
        rig.store.save(session, to: .session)
        await rig.player.start()
        rig.player.persistSession()
        let written = try #require(await SessionSnapshot.load(from: rig.store))
        #expect(written.recommended == [1] && written.suggested == [1])
    }

    @Test func savesAndRestoresTheSessionPaused() async throws {
        let first = await started().play(songs("a", "b", "c"), startAt: 1)
        first.audio.currentTime = 42
        first.player.persistSession()

        let second = await started(Rig(store: first.store))
        #expect(second.player.current?.id == "b")
        #expect(second.player.queue.count == 3)
        #expect(second.player.currentTime == 42)
        #expect(!second.player.isPlaying)
        #expect(second.audio.played.isEmpty, "nothing loads until played")
        await second.settle()
        #expect(second.audio.warmed.isEmpty, "paused restore at launch warms nothing over the wire")
        #expect(!second.music.calls.contains("stream b"))
        second.player.togglePlayPause()
        await second.settle()
        let resumed = try #require(second.audio.played.last)
        #expect(resumed.item.id.hasPrefix("b#") && resumed.from == 42)
        #expect(!second.music.calls.contains("stream b"), "the last launch's stream plays without asking again")
    }

    @Test func aRelaunchKeepsTheOrderShuffleWasTurnedOnOver() async {
        let first = await started()
        first.settings.value.shuffle = .on
        await first.play(songs("a", "b", "c", "d", "e"), startAt: 2)
        first.player.persistSession()

        let second = Rig(store: first.store)
        second.settings.value.shuffle = .on
        _ = await started(second)
        #expect(second.player.queue.items.map(\.id) == first.player.queue.items.map(\.id))
        second.player.setShuffle(.off)
        #expect(second.player.queue.items.map(\.id) == ["a", "b", "c", "d", "e"])
    }

    @Test func aSeekMadeBeforeTheFirstSoundIsSaved() async {
        let first = await started()
        first.player.play(songs("a", "b"), startAt: 0)
        await first.settle()
        first.player.setPaused(true)
        first.player.seek(to: 80)
        first.player.persistSession()

        let second = await started(Rig(store: first.store))
        #expect(second.player.currentTime == 80)
    }

    @Test func reusesSavedStreamsUpToThreeHoursAndDefersStaleResolveUntilPlay() async throws {
        var queue = Queue<Track>(seed: 1)
        queue.set(items: songs("a"), start: 0, shuffle: false)

        // Two hours old is still within the 3-hour window and replays with zero `/player` calls
        let freshRig = Rig()
        var fresh = try #require(SessionSnapshot(queue, position: 0, duration: 200))
        fresh.stream = .init(stream: FakeMusic.stream("a"), resolved: .now.addingTimeInterval(-2 * 60 * 60), quality: .high)
        freshRig.store.save(fresh, to: .session)
        await freshRig.player.start()
        await freshRig.settle()
        #expect(freshRig.music.calls.isEmpty, "paused restore hits nothing on the wire")
        freshRig.player.togglePlayPause()
        await freshRig.settle()
        #expect(!freshRig.music.calls.contains("stream a"), "2-hour-old saved stream still plays without asking")

        // Past 3 hours or future-dated stays quiet while paused, then resolves on Play
        for resolved in [Date.now.addingTimeInterval(-4 * 60 * 60), .now.addingTimeInterval(60)] {
            let rig = Rig()
            var snapshot = try #require(SessionSnapshot(queue, position: 0, duration: 200))
            snapshot.stream = .init(stream: FakeMusic.stream("a"), resolved: resolved, quality: .high)
            rig.store.save(snapshot, to: .session)
            await rig.player.start()
            await rig.settle()
            #expect(!rig.music.calls.contains("stream a"), "paused launch does not resolve stale stream")
            #expect(rig.audio.warmed.isEmpty)
            rig.player.persistSession()
            let cleaned = try #require(await SessionSnapshot.load(from: rig.store))
            #expect(cleaned.stream == nil)
            rig.player.togglePlayPause()
            await rig.settle()
            #expect(rig.music.calls.contains("stream a"), "resolved once the user presses Play")
        }
    }

    @Test func aPauseOffScreenSavesThePlaceAtOnce() async throws {
        let rig = await started().play(songs("a", "b"))
        await rig.soundStarts()
        rig.player.downloads.lyrics.onScreen = false
        rig.audio.currentTime = 42
        rig.player.setPaused(true)
        #expect(try #require(await SessionSnapshot.load(from: rig.store)).position == 42)
    }

    @Test func seeksBeforeLoadingStartThere() async throws {
        let second = await restored(at: 0)
        second.player.seek(to: 80)
        #expect(second.player.currentTime == 80)
        #expect(second.player.lastSeek == Seek(count: 1, to: 80), "told, though nothing plays to move")
        second.player.togglePlayPause()
        await second.settle()
        #expect(try #require(second.audio.played.last).from == 80)
    }

    @Test func theShownPlaceWaitsForTheSongToSound() async {
        let rig = await started().play(songs("a", "b"))
        rig.player.next()
        await rig.settle()
        // The engine yet to reach the new song still counts the last one's
        rig.audio.currentTime = 120
        #expect(rig.player.currentTime == 0, "not the last song's place")
        rig.player.seek(to: 50)
        rig.audio.currentTime = 120
        #expect(rig.player.currentTime == 50 && rig.audio.seeks == [50])
        await rig.soundStarts()
        rig.audio.currentTime = 51
        #expect(rig.player.currentTime == 51)
    }

    @Test func skipsMoveFromThePlaceWithinTheSong() async {
        let second = await restored(at: 42)
        second.player.skip(by: 30)
        #expect(second.player.currentTime == 72)
        second.player.skip(by: 500)
        #expect(second.player.currentTime == 199.5, "short of the end")
        second.player.skip(by: -500)
        #expect(second.player.currentTime == 0)
    }

    @Test func aStopKeepsARestoredPlace() async {
        let second = await restored(at: 42)
        second.player.stop()
        #expect(second.player.currentTime == 42)
    }

    @Test func previousRestartsASongRestoredAtItsLastPlace() async throws {
        let second = await restored(at: 42)
        second.player.previous()
        #expect(second.player.current?.id == "b")
        #expect(second.player.currentTime == 0)
        second.player.togglePlayPause()
        await second.settle()
        #expect(try #require(second.audio.played.last).from == 0)
    }

    @Test func aRestoredSongChosenAfreshStartsOver() async throws {
        let second = await restored(at: 42)
        second.player.play(songs("a", "b"), startAt: 1)
        await second.settle()
        let played = try #require(second.audio.played.last)
        #expect(played.item.id.hasPrefix("b#") && played.from == 0)
    }

    /// Relaunched paused on b at `seconds`
    private func restored(at seconds: Double) async -> Rig {
        let first = await started().play(songs("a", "b"), startAt: 1)
        first.audio.currentTime = seconds
        first.player.persistSession()
        let second = await started(Rig(store: first.store))
        #expect(second.player.currentTime == seconds)
        return second
    }

    @Test func twentyFourTrackAdvancesNeverRewriteFullSessionJSONAndRestoreExactly() async throws {
        let rig = await started()
        let tracks = (0..<SessionSnapshot.limit).map { song("t\($0)", seconds: 200) }
        await rig.play(tracks, startAt: 0)
        rig.player.persistSession()
        let fullAt = try #require(rig.store.modifiedAt(.session))
        #expect(!rig.store.exists(.sessionState), "fresh full write leaves no delta file behind")

        // Backdate session.json so any accidental rewrite changes its mtime noticeably
        let baseline = fullAt.addingTimeInterval(-120)
        let snapshot = try #require(rig.store.load(SessionSnapshot.self, from: .session))
        let batch = try #require(snapshot.batch)
        let sessionURL = rig.store.downloads.deletingLastPathComponent().appending(path: "session.json")
        #expect(sessionURL.touch(at: baseline))
        let backdated = try #require(rig.store.modifiedAt(.session))
        #expect(backdated < fullAt)

        for step in 1...24 {
            rig.player.next()
            await rig.settle()
            await rig.soundStarts()
            rig.audio.currentTime = Double(step * 3)
            rig.player.persistSession()
        }

        #expect(rig.store.modifiedAt(.session) == backdated, "24 track advances over a 500-track queue must not rewrite session.json")
        #expect(rig.store.exists(.sessionState))
        let state = try #require(rig.store.load(SessionSnapshot.State.self, from: .sessionState))
        #expect(state.batch == batch && state.index == 24 && state.position == 72 && state.duration == 200)
        #expect(state.stream?.stream.url == FakeMusic.stream("t24").url)

        let relaunched = await started(Rig(store: rig.store))
        #expect(relaunched.player.queue.count == SessionSnapshot.limit)
        #expect(relaunched.player.current?.id == "t24")
        #expect(relaunched.player.currentTime == 72)
        #expect(relaunched.player.duration == 200)
        relaunched.player.togglePlayPause()
        await relaunched.settle()
        #expect(!relaunched.music.calls.contains("stream t24"), "restored delta stream plays without asking again")

        let stale = SessionSnapshot.State(batch: UUID(), index: 0, position: 1, duration: 99, stream: nil)
        rig.store.save(stale, to: .sessionState)
        let loaded = try #require(await SessionSnapshot.load(from: rig.store))
        #expect(loaded.index == 0 && loaded.position == 0, "falls back to session.json when delta batch mismatches")
    }

    @Test func legacySessionWithoutBatchOrDeltaLoadsCleanly() async throws {
        let rig = Rig()
        var queue = Queue<Track>(seed: 1)
        queue.set(items: songs("a", "b"), start: 1, shuffle: false)
        let legacy = try #require(SessionSnapshot(queue, position: 33, duration: 200))
        #expect(legacy.batch == nil)
        rig.store.save(legacy, to: .session)
        // Stray delta file cannot corrupt a legacy unstamped session.json
        rig.store.save(SessionSnapshot.State(batch: UUID(), index: 0, position: 99, duration: 10, stream: nil), to: .sessionState)

        let loaded = try #require(await SessionSnapshot.load(from: rig.store))
        #expect(loaded.index == 1 && loaded.position == 33 && loaded.batch == nil)
    }

    @Test func presentSkipsPersistSoonWhileResolving() async {
        let rig = await started()
        rig.music.set { $0.held = ["a"] }
        defer { rig.music.release("a") }
        rig.player.play(songs("a"))
        await rig.yieldToTasks()
        #expect(!rig.player.sessionSaving.isPending, "skip scheduling a write while stream is still resolving")
        rig.music.release("a")
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.sessionSaving.isPending, "scheduled once stream loads and sound starts")
    }

    @Test func interruptingStorySoundtrackWithSameCountAndRevisionRewritesSessionJSON() async throws {
        let rig = await started()
        // Play twice so the user's queue is at revision 2 with 3 tracks
        await rig.play(songs("0"))
        await rig.play(songs("a", "b", "c"), startAt: 0)
        #expect(rig.player.queue.revision == 2 && rig.player.queue.count == 3)
        rig.player.persistSession()

        // Replay Story calls takeOverQueue() (fresh Queue) and sets candidates (revision 1)
        #expect(rig.player.beginStorySoundtrack(songs("s1", "s2")))
        await rig.settle()
        #expect(rig.player.isPlayingStorySoundtrack)

        // Interrupting Replay Story with a new 3-track queue lands on revision 2 again, matching count & revision
        await rig.play(songs("x", "y", "z"), startAt: 0)
        #expect(!rig.player.isPlayingStorySoundtrack)
        #expect(rig.player.queue.revision == 2 && rig.player.queue.count == 3)
        rig.player.persistSession()

        let reloaded = try #require(await SessionSnapshot.load(from: rig.store))
        #expect(reloaded.queue.map(\.id) == ["x", "y", "z"], "new queue must rewrite session.json instead of colliding with pre-story queue")
    }
}
