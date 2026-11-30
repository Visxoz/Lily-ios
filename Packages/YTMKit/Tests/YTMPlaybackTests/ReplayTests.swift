import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct ReplayTests {
    private func kept(_ rig: Rig, _ id: String) -> ReplayStats.Tally? {
        rig.player.replay.stats.months.first?.songs[id]
    }

    @Test func aPlayCountsOnceWithAllItsTime() async {
        let rig = await started()
        await rig.play(songs("a"))
        rig.tick(through: 0...150)
        rig.player.setPaused(true)
        #expect(kept(rig, "a") == ReplayStats.Tally(plays: 1, seconds: 150), "past the scrobble at half the song")
    }

    @Test func thePlaysTimeGoesInAsTheNextStarts() async {
        let rig = await started()
        await rig.play(songs("a", "b"))
        rig.tick(through: 0...60)
        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        #expect(kept(rig, "a")?.seconds == 60)
    }

    @Test func aGaplessAdvanceEndsThePlay() async throws {
        let rig = await started()
        await rig.play(songs("a", "b"))
        rig.tick(through: 0...186)
        await rig.settle()
        let next = try #require(rig.audio.next)
        rig.player.handle(.advanced(id: next.id))
        await rig.settle()
        #expect(kept(rig, "a") == ReplayStats.Tally(plays: 1, seconds: 186))
        #expect(kept(rig, "b") == nil, "not heard yet")
    }

    @Test func repeatOneAndARestartEachCountAgain() async throws {
        let rig = await started()
        rig.settings.value.repeatMode = .one
        rig.player.apply(rig.settings.value)
        await rig.play(songs("a"))
        rig.tick(through: 0...190)
        await rig.settle()
        let again = try #require(rig.audio.next)
        rig.player.handle(.advanced(id: again.id))
        await rig.settle()
        rig.tick(through: 0...40)
        rig.player.previous()
        await rig.settle()
        await rig.soundStarts()
        rig.tick(through: 0...40)
        rig.player.setPaused(true)
        #expect(kept(rig, "a") == ReplayStats.Tally(plays: 3, seconds: 270))
    }

    @Test func aPausedHistoryLeavesReplayOut() async {
        let rig = await started()
        rig.settings.value.historyPaused = true
        await rig.play(songs("a"))
        rig.tick(through: 0...60)
        rig.player.setPaused(true)
        #expect(rig.player.replay.stats.isEmpty)
    }

    @Test func timeHeardWithHistoryPausedMidSongIsDropped() async {
        let rig = await started()
        await rig.play(songs("a", "b"))
        rig.tick(through: 0...30)
        rig.settings.value.historyPaused = true
        rig.tick(through: 31...100)
        rig.player.setPaused(true)
        rig.settings.value.historyPaused = false
        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        #expect(kept(rig, "a") == ReplayStats.Tally(plays: 1, seconds: 30))
    }

    @Test func aPlayWhoseCountWasDroppedKeepsNoTime() async {
        let rig = await started()
        await rig.play(songs("a", "b"))
        rig.tick(through: 0...40)
        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        rig.tick(through: 0...20)
        rig.settings.value.historyPaused = true
        rig.tick(through: 21...40)
        rig.settings.value.historyPaused = false
        rig.tick(through: 41...60)
        rig.player.setPaused(true)
        #expect(kept(rig, "b") == nil)
        #expect(rig.player.replay.stats.months.first?.total == ReplayStats.Tally(plays: 1, seconds: 40), "nor in the month's total")
    }

    @Test func anUnreadableFileIsSetAsideRatherThanSavedOver() async throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-replay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "replay.json")
        try Data("{".utf8).write(to: file)
        let store = FileStore(directory: directory)
        let replay = ReplayStore(store: store)
        await replay.load()
        replay.add(song("a"), plays: 1, seconds: 60, startedAt: .now)
        replay.saveNow()
        // Waits for the save
        #expect(store.load(ReplayStats.self, from: .replay)?.isEmpty == false)
        // FileStore names the set-aside copy
        #expect(try Data(contentsOf: file.appendingPathExtension("unreadable")) == Data("{".utf8))
    }

    @Test func aFileLockedBeforeFirstUnlockIsNeverSavedOver() async throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-replay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "replay.json")
        let path = file.path(percentEncoded: false)
        var old = ReplayStats()
        old.add(song("a"), plays: 1, seconds: 60, at: .now, calendar: .autoupdatingCurrent)
        let bytes = try JSONEncoder().encode(old)
        try bytes.write(to: file)
        // Unreadable as a locked file is, though the folder still takes a write over it
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        let store = FileStore(directory: directory)
        let replay = ReplayStore(store: store)
        await replay.load()
        replay.add(song("b"), plays: 1, seconds: 60, startedAt: .now)
        replay.saveNow()
        await replay.load()
        // Waits for queued saves
        #expect(store.isUnreadable(.replay))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        #expect(try Data(contentsOf: file) == bytes)
        await replay.load()
        replay.add(song("c"), plays: 1, seconds: 60, startedAt: .now)
        replay.saveNow()
        let saved = try #require(store.load(ReplayStats.self, from: .replay))
        #expect(["a", "b", "c"].allSatisfy { saved.months.first?.songs[$0] == ReplayStats.Tally(plays: 1, seconds: 60) })
    }
}
