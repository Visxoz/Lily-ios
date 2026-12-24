import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct ReplayTests {
    @Test func aBackupsCountsAreBoundedOnDecode() throws {
        let tally = try JSONDecoder().decode(ReplayStats.Tally.self, from: Data(#"{"plays":9223372036854775807,"seconds":-5}"#.utf8))
        #expect(tally == ReplayStats.Tally(plays: 1 << 40, seconds: 0))
    }

    @Test func aBackupsImpossibleMonthsAreLeftOut() throws {
        let months = ["{\"year\":2026,\"month\":12}", "{\"year\":9223372036854775807,\"month\":1}", "{\"year\":2026,\"month\":-4}"]
            .map { #"{"key":\#($0),"songs":{}}"# }.joined(separator: ",")
        let stats = try JSONDecoder().decode(ReplayStats.self, from: Data(#"{"months":[\#(months)],"tracks":{}}"#.utf8))
        #expect(stats.months.map(\.key) == [ReplayMonth(year: 2026, month: 12)])
    }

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
        old.add(.init(song("a"), plays: 1, seconds: 60, at: .now, calendar: .autoupdatingCurrent))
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
        #expect(store.readStatus(ReplayStats.self, from: .replay) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        #expect(try Data(contentsOf: file) == bytes)
        await replay.load()
        replay.add(song("c"), plays: 1, seconds: 60, startedAt: .now)
        replay.saveNow()
        let saved = try #require(store.load(ReplayStats.self, from: .replay))
        #expect(["a", "b", "c"].allSatisfy { saved.months.first?.songs[$0] == ReplayStats.Tally(plays: 1, seconds: 60) })
    }

    private func json(_ stats: ReplayStats) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(stats)
    }

    /// As the next launch reads it
    private func reread(_ directory: URL) async throws -> Data {
        let replay = ReplayStore(store: FileStore(directory: directory))
        await replay.load()
        return try json(replay.stats)
    }

    @Test func newListensAreSavedAloneAndReadBackOnce() async throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-replay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (whole, recent) = (directory.appending(path: "replay.json"), directory.appending(path: "replay-recent.json"))
        let store = FileStore(directory: directory)
        // A month full of ties, where the song dropped for a new one must be the same after a relaunch
        var full = ReplayStats()
        for index in 0..<ReplayStats.songLimit {
            full.add(.init(song("s\(index)"), plays: 1, seconds: 60, at: .now, calendar: .autoupdatingCurrent))
        }
        store.save(full, to: .replay)
        let replay = ReplayStore(store: store)
        await replay.load()
        replay.add(song("a"), plays: 1, seconds: 60, startedAt: .now)
        replay.saveNow()
        #expect(!store.exists(.recentReplay), "a file from before is first written again with a stamp")
        let written = try Data(contentsOf: whole)

        for (index, id) in ["b", "b", "c", "a"].enumerated() {
            replay.add(song(id), plays: index == 1 ? 0 : 1, seconds: 45.6, startedAt: .now.addingTimeInterval(Double(index)))
            replay.saveNow()
            #expect(store.exists(.recentReplay))
            #expect(try await reread(directory) == json(replay.stats))
        }
        let relaunchedStore = FileStore(directory: directory)
        let relaunched = ReplayStore(store: relaunchedStore)
        await relaunched.load()
        relaunched.add(song("f"), plays: 1, seconds: 30, startedAt: .now)
        relaunched.saveNow()
        replay.add(song("f"), plays: 1, seconds: 30, startedAt: .now)
        #expect(relaunchedStore.exists(.recentReplay))
        #expect(try await reread(directory) == json(relaunched.stats))
        #expect(try Data(contentsOf: whole) == written, "nor does a relaunch write it whole")

        // As when quitting between writing the whole file and dropping the old list
        let stale = try Data(contentsOf: recent)
        for _ in 0..<ReplayStore.recentLimit { replay.add(song("d"), plays: 1, seconds: 10, startedAt: .now) }
        replay.saveNow()
        #expect(!store.exists(.recentReplay), "enough to write whole again")
        try stale.write(to: recent)
        #expect(try await reread(directory) == json(replay.stats))

        // Locked, the list is waited for rather than left out
        replay.add(song("e"), plays: 1, seconds: 10, startedAt: .now)
        replay.saveNow()
        #expect(store.exists(.recentReplay))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: recent.path(percentEncoded: false))
        #expect(await ReplayStore(store: FileStore(directory: directory)).backup() == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: recent.path(percentEncoded: false))
        #expect(try await reread(directory) == json(replay.stats))

        let cleared = try Data(contentsOf: recent)
        replay.clear()
        #expect(!store.exists(.replay) && !store.exists(.recentReplay))
        try cleared.write(to: recent)
        #expect(try await reread(directory) == json(ReplayStats()), "never without the file it follows")
    }

    /// Only the whole file holds these, so a save of new listens alone would lose them
    @Test(arguments: ["portrait", "import", "restore", "played before the read"])
    func otherChangesAreSavedWhole(_ change: String) async throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-replay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var store = FileStore(directory: directory)
        var replay = ReplayStore(store: store)
        await replay.load()
        for id in ["a", "b"] {
            replay.add(song(id), plays: 1, seconds: 60, startedAt: .now)
            replay.saveNow()
            // Waits for the save, which the next would otherwise overtake
            #expect(store.exists(.replay))
        }
        #expect(store.exists(.recentReplay))
        switch change {
        case "portrait":
            replay.storeArtistThumbnails(["UCx": "https://lh3.googleusercontent.com/x=w240-h240-p-l90-rj"])
        case "import":
            var history = ListeningHistory(source: .lastFM)
            let importedAt = try #require(Calendar.autoupdatingCurrent.date(byAdding: .month, value: -1, to: .now))
            history.append(title: "Imported", artist: "Band", album: "", at: importedAt)
            #expect(await replay.add(history, songs: [:]) == true)
        case "restore":
            var backup = ReplayStats()
            backup.add(.init(song("z"), plays: 1, seconds: 60, at: .now, calendar: .autoupdatingCurrent))
            replay.restore(backup)
        default:
            store = FileStore(directory: directory)
            replay = ReplayStore(store: store)
            replay.add(song("c"), plays: 1, seconds: 60, startedAt: .now)
            await replay.load()
        }
        replay.saveNow()
        #expect(store.exists(.replay))
        #expect(try await reread(directory) == json(replay.stats))
        replay.add(song("d"), plays: 1, seconds: 60, startedAt: .now)
        replay.saveNow()
        #expect(store.exists(.replay))
        #expect(try await reread(directory) == json(replay.stats))
    }

    @Test func oldDayNumbersAreRepairedOnLoadAndRestoreThenSavedWhole() async throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-replay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try #require(ReplayStats.dayNumber(year: 2026, month: 11, day: 1, calendar: .autoupdatingCurrent))
        let file = """
        {"months": [{"key": {"year": 2026, "month": 11}, "songs": {"a": {"plays": 2, "seconds": 720}}, "days": [600, 120]}],
         "tracks": {"a": {"title": "Song a"}}, "batch": "\(UUID().uuidString)",
         "daily": [{"key": \(first + 2), "songs": {"a": {"plays": 1, "seconds": 120}}, "total": {"plays": 1, "seconds": 120}},
                   {"key": \(first + 1), "songs": {"a": {"plays": 1, "seconds": 600}}, "total": {"plays": 1, "seconds": 600}}]}
        """
        let old = try JSONDecoder().decode(ReplayStats.self, from: Data(file.utf8))
        let store = FileStore(directory: directory)
        store.save(old, to: .replay)
        let replay = ReplayStore(store: store)
        await replay.load()
        #expect(replay.stats.daily.map(\.key) == [first + 1, first])
        replay.add(song("b"), plays: 1, seconds: 60, startedAt: .now)
        replay.saveNow()
        #expect(!store.exists(.recentReplay), "never beside a file of old numbers")
        #expect(try await reread(directory) == json(replay.stats))
        replay.restore(old)
        #expect(replay.stats.daily.map(\.key) == [first + 1, first])
    }

    @Test func listensAreSavedWholeUntilTheirFileIsOnDisk() async throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-replay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let replay = ReplayStore(store: store)
        await replay.load()
        // A file where the folder should be fails the save
        try Data().write(to: directory)
        replay.add(song("a"), plays: 1, seconds: 60, startedAt: .now)
        replay.saveNow()
        #expect(!store.exists(.replay))
        try FileManager.default.removeItem(at: directory)
        for id in ["b", "c"] {
            replay.add(song(id), plays: 1, seconds: 60, startedAt: .now)
            replay.saveNow()
            #expect(!store.exists(.recentReplay))
            #expect(try await reread(directory) == json(replay.stats))
        }
    }

    @Test func bulkRevisionTracksBulkMutationsAndRolloverEviction() async throws {
        let calendar = Calendar.autoupdatingCurrent
        let emptyDir = URL.temporaryDirectory.appending(path: "ytm-bulk-empty-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        let emptyReplay = ReplayStore(store: FileStore(directory: emptyDir))
        await emptyReplay.load()
        #expect(emptyReplay.revision == 0 && emptyReplay.bulkRevision == 0)

        // Seeded load bumps both once, second load bumps neither
        let seededDir = URL.temporaryDirectory.appending(path: "ytm-bulk-seeded-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: seededDir) }
        let seededStore = FileStore(directory: seededDir)
        var initial = ReplayStats()
        initial.add(.init(song("seed"), plays: 1, seconds: 60, at: .now, calendar: calendar))
        seededStore.save(initial, to: .replay)
        let replay = ReplayStore(store: seededStore)
        await replay.load()
        #expect(replay.revision == 1 && replay.bulkRevision == 1)
        await replay.load()
        #expect(replay.revision == 1 && replay.bulkRevision == 1)

        // Live same-year play bumps revision only, no-ops bump neither
        replay.add(song("a"), plays: 1, seconds: 60, startedAt: .now)
        #expect(replay.revision == 2 && replay.bulkRevision == 1)
        replay.add(song("a"), plays: 0, seconds: 0.2, startedAt: .now)
        #expect(replay.revision == 2 && replay.bulkRevision == 1)
        let uncounted = try #require(calendar.date(byAdding: .month, value: -2, to: .now))
        replay.add(song("x"), plays: 0, seconds: 30, startedAt: uncounted)
        #expect(replay.revision == 2 && replay.bulkRevision == 1)

        // Cross-year play bumps both
        let previousYear = try #require(calendar.date(byAdding: .year, value: -1, to: .now))
        replay.add(song("b"), plays: 1, seconds: 60, startedAt: previousYear)
        #expect(replay.revision == 3 && replay.bulkRevision == 2)

        // History import bumps both once, duplicate import bumps neither
        var history = ListeningHistory(source: .lastFM)
        let importDate = try #require(calendar.date(byAdding: .month, value: -18, to: .now))
        history.append(title: "Imported", artist: "Band", album: "", at: importDate)
        #expect(await replay.add(history, songs: [:]) == true)
        #expect(replay.revision == 4 && replay.bulkRevision == 3)
        #expect(await replay.add(history, songs: [:]) == false)
        #expect(replay.revision == 4 && replay.bulkRevision == 3)

        // Locked file import returns nil and bumps neither
        let lockedDir = URL.temporaryDirectory.appending(path: "ytm-bulk-locked-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: lockedDir) }
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let lockedFile = lockedDir.appending(path: "replay.json")
        try JSONEncoder().encode(initial).write(to: lockedFile)
        let lockedPath = lockedFile.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: lockedPath)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lockedPath) }
        let lockedReplay = ReplayStore(store: FileStore(directory: lockedDir))
        #expect(await lockedReplay.add(history, songs: [:]) == nil)
        #expect(lockedReplay.revision == 0 && lockedReplay.bulkRevision == 0)

        // Restore and clear each bump both
        replay.restore(initial)
        #expect(replay.revision == 5 && replay.bulkRevision == 4)
        replay.clear()
        #expect(replay.revision == 6 && replay.bulkRevision == 5)

        // 36-month rollover eviction bumps bulkRevision even on a live current-year play
        var full = ReplayStats()
        for offset in 1...ReplayStats.monthLimit {
            let date = try #require(calendar.date(byAdding: .month, value: -offset, to: .now))
            full.add(.init(song("m\(offset)"), plays: 1, seconds: 60, at: date, calendar: calendar))
        }
        replay.restore(full)
        let revBefore = replay.revision
        let bulkBefore = replay.bulkRevision
        replay.add(song("rollover"), plays: 1, seconds: 60, startedAt: .now)
        #expect(replay.revision == revBefore + 1)
        #expect(replay.bulkRevision == bulkBefore + 1)
    }

    @Test func storeArtistThumbnailsPersistsAndSurvivesLoadAndImport() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-replay-portraits-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        var initial = ReplayStats()
        initial.add(.init(Track(id: "seed", title: "Seed", artists: [ArtistRef(id: "UCx", name: "X")]), plays: 1, seconds: 60, at: .now, calendar: .autoupdatingCurrent))
        store.save(initial, to: .replay)

        // Portraits stored before disk load merge into the loaded stats
        let replay = ReplayStore(store: store)
        #expect(replay.isEmpty)
        replay.storeArtistThumbnails(["UCx": "https://lh3.googleusercontent.com/portrait=w1440-h600-p-l90-rj"])
        #expect(replay.revision == 0 && replay.bulkRevision == 0 && replay.isEmpty)
        await replay.load()
        #expect(!replay.isEmpty)
        let expected = "https://lh3.googleusercontent.com/portrait=w240-h240-p-l80-rj"
        #expect(replay.stats.artistThumbnail(for: "UCx") == expected)

        let revBefore = replay.revision
        let bulkBefore = replay.bulkRevision
        replay.storeArtistThumbnails(["UCy": "https://lh3.googleusercontent.com/y=w240-h240-p-l90-rj"])
        #expect(replay.revision == revBefore && replay.bulkRevision == bulkBefore)

        // A history import preserves stored artist portraits
        var history = ListeningHistory(source: .lastFM)
        let importedAt = try #require(Calendar.autoupdatingCurrent.date(byAdding: .month, value: -1, to: .now))
        history.append(title: "Imported", artist: "Band", album: "", at: importedAt)
        #expect(await replay.add(history, songs: [:]) == true)
        #expect(replay.stats.artistThumbnail(for: "UCx") == expected)
        #expect(replay.stats.artistThumbnail(for: "UCy") == "https://lh3.googleusercontent.com/y=w240-h240-p-l80-rj")
        let saved = try #require(store.load(ReplayStats.self, from: .replay))
        #expect(saved.artistThumbnail(for: "UCx") == expected)
    }
}
