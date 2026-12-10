import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

extension PlayerControllerTests {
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
            rig.player.togglePlayPause()
            await rig.settle()
            #expect(rig.music.calls.contains("stream a"), "resolved once the user presses Play")
        }
    }

    @Test func seeksBeforeLoadingStartThere() async throws {
        let first = await started()
        first.player.play(songs("a"))
        await first.settle()
        first.player.persistSession()
        let second = await started(Rig(store: first.store))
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
}
