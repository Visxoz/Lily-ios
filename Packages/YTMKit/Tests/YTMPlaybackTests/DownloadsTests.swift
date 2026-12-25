import Foundation
import Observation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct DownloadsTests {
    @Test func waitForTheLaunchToSettle() async {
        let rig = Rig()
        #expect(rig.player.downloads.held, "not competing with Home")
        await rig.player.start()
        await rig.untilReleased()
    }

    @Test func removingAPlaylistKeepsTheSongsSomethingElseHolds() {
        let downloads = Rig().player.downloads
        let (a, b) = (song("a"), song("b"))
        downloads.index.singles = [a]
        downloads.index.collections = [DownloadedCollection(route: .playlist("PL"), title: "List", subtitle: "", thumbnail: nil, tracks: [a, b])]
        downloads.index.songs = ["a": downloaded(a), "b": downloaded(b)]
        #expect(!downloads.canRemove("a"), "the playlist holds it too")

        downloads.remove(.playlist("PL"))
        #expect(downloads.state(of: "a") == .downloaded)
        #expect(downloads.state(of: "b") == .none)
        #expect(downloads.state(of: .playlist("PL")) == .none)
        #expect(downloads.canRemove("a"))
    }

    @Test func pruningAfterAnIndexChangeHonoursReplacementsOfTheSameSize() {
        let downloads = Rig().player.downloads
        let (a, b, c) = (song("a"), song("b"), song("c"))
        downloads.index = DownloadIndex(songs: ["a": downloaded(a), "b": downloaded(b)], singles: [a, b])
        downloads.reconcile()
        #expect(downloads.page?.headerTracks.count == 2)
        let bytes = downloads.bytes
        downloads.reconcile()
        downloads.index.songs = ["c": downloaded(c), "b": downloaded(b)]
        downloads.reconcile()
        #expect(downloads.index.songs.keys.sorted() == ["b"])
        #expect(downloads.page?.headerTracks == [b])
        #expect(downloads.bytes == bytes / 2)
        #expect(downloads.state(of: "a") == .waiting)
        downloads.index.singles = [a]
        downloads.reconcile()
        #expect(downloads.index.songs.isEmpty)
        #expect(downloads.bytes == 0)
    }

    @Test func downloadListingStaysNewestFirstAndRejectsClockChanges() {
        let a = downloaded(song("a"))
        var b = downloaded(song("b"))
        b.added = a.added.addingTimeInterval(5)
        var c = downloaded(song("c"))
        c.added = b.added.addingTimeInterval(1)
        let wanted = [c.track, a.track, song("d"), b.track]
        var listing = DownloadListing(["a": a], wanted: wanted)
        #expect(listing.missing == [0, 2, 3])
        let newer = listing.record(b)
        let tied = listing.record(b)
        let earlier = listing.record(a)
        let latest = listing.record(c)
        #expect(newer)
        #expect(!tied)
        #expect(!earlier)
        #expect(latest)
        #expect(listing.tracks.map(\.id) == ["a"])
        #expect(listing.bytes == a.stream.contentLength + b.stream.contentLength + c.stream.contentLength)
        listing.includeArrivals(["a": a, "b": b, "c": c], wanted: wanted)
        #expect(listing.tracks.map(\.id) == ["c", "b", "a"])
        #expect(listing.missing == [2])
    }

    @Test(.timeLimit(.minutes(1))) func aDownloadAfterAClockChangeRebuildsTheOpenPage() async throws {
        let rig = await started()
        let downloads = rig.player.downloads
        let (a, b) = (song("a"), song("b"))
        var existing = downloaded(a)
        existing.added = .distantFuture
        try rig.cache("b", asked: StreamAsk(quality: .normal, premiumPath: false))
        downloads.adoptCached = { _, _ in true }
        downloads.index = DownloadIndex(songs: [a.id: existing], singles: [a, b])
        downloads.reconcile()
        #expect(downloads.page?.headerTracks == [a])
        #expect(downloads.bytes == existing.stream.contentLength)

        for await active in Observations({ downloads.isActive }) where !active { break }
        #expect(downloads.page?.headerTracks == [a, b])
        #expect(downloads.bytes == existing.stream.contentLength + FakeMusic.stream(b.id).contentLength)
        #expect(downloads.page?.sections.count == 1)
    }

    /// A store whose downloads index holds `bytes`, with the songs' audio beside it, the first's returned
    private func storeWithIndex(_ bytes: String, songs: [String] = ["a"]) throws -> (FileStore, index: URL, song: URL) {
        let directory = URL.temporaryDirectory.appending(path: "ytm-tests-\(UUID().uuidString)")
        let store = FileStore(directory: directory)
        let folder = store.downloads.appending(path: "Audio", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = songs.map { folder.appending(path: "\($0)-251") }
        for song in audio { try Data("audio".utf8).write(to: song) }
        let index = directory.appending(path: "downloads.json")
        try Data(bytes.utf8).write(to: index)
        return (store, index, audio[0])
    }

    @Test func anUndecodableIndexIsSetAsideAndItsSongsKept() async throws {
        let (store, index, song) = try storeWithIndex("not json")
        defer { try? FileManager.default.removeItem(at: index.deletingLastPathComponent()) }
        let rig = await started(Rig(store: store))
        rig.player.downloads.saveNow()
        await rig.yieldToTasks()
        #expect(store.isSetAside(.downloads))
        // A later launch still lists its downloads, for Spotlight
        let next = await started(Rig(store: store))
        #expect(next.player.downloads.downloadedTracks != nil)
        #expect(FileManager.default.fileExists(atPath: song.path(percentEncoded: false)), "its songs may still be listed in it")
    }

    @Test func aLockedIndexIsNeverSavedOver() async throws {
        let (store, index, song) = try storeWithIndex("locked")
        defer { try? FileManager.default.removeItem(at: index.deletingLastPathComponent()) }
        let path = index.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        let rig = await started(Rig(store: store))
        rig.player.downloads.saveNow()
        await rig.yieldToTasks()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        // Also waits for any queued save
        #expect(!store.isSetAside(.downloads))
        #expect(try String(contentsOf: index, encoding: .utf8) == "locked")
        #expect(FileManager.default.fileExists(atPath: song.path(percentEncoded: false)))
    }

    @Test func removingAllFreesASetAsideIndexsSongs() async throws {
        let (store, index, song) = try storeWithIndex("not json")
        defer { try? FileManager.default.removeItem(at: index.deletingLastPathComponent()) }
        let rig = await started(Rig(store: store))
        #expect(!rig.player.downloads.isEmpty, "Remove all stays offered")
        rig.player.downloads.removeAll()
        #expect(rig.player.downloads.isEmpty)
        await rig.yieldToTasks()
        // Queues behind the downloader's removal
        await rig.player.downloads.refreshSaved()
        #expect(!store.isSetAside(.downloads))
        #expect(!FileManager.default.fileExists(atPath: song.path(percentEncoded: false)))
    }

    @Test func anIndexLockedAtLaunchIsReadOnReturn() async throws {
        let (store, index, _) = try storeWithIndex("")
        defer { try? FileManager.default.removeItem(at: index.deletingLastPathComponent()) }
        store.save(DownloadIndex(songs: ["a": downloaded(song("a"))], singles: [song("a")]), to: .downloads)
        let path = index.path(percentEncoded: false)
        #expect(store.exists(.downloads))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        let rig = await started(Rig(store: store))
        let downloads = rig.player.downloads
        downloads.download(song("b"))
        await downloads.loadIndex()
        #expect(downloads.downloadedTracks == nil, "still locked")
        #expect(downloads.progress["b"] == nil, "nothing downloads until it's read")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        await downloads.loadIndex()
        #expect(downloads.downloadedTracks?.map(\.id) == ["a"])
        #expect(downloads.index.singles.map(\.id) == ["b", "a"], "what was picked while locked is kept")
        #expect(store.load(DownloadIndex.self, from: .downloads)?.singles.count == 2)
    }

    /// The index and the songs finished since, as they lie on the phone
    private struct SavedPair {
        var index: Data?
        var recent: Data?

        init(_ directory: URL) {
            index = try? Data(contentsOf: directory.appending(path: "downloads.json"))
            recent = try? Data(contentsOf: directory.appending(path: "downloads-recent.json"))
        }

        /// A launch that finds these beside the audio of a to d
        @MainActor func launched(_ check: (YTMPlayback.Downloads, FileStore, _ audio: [String]) async throws -> Void) async throws {
            let directory = URL.temporaryDirectory.appending(path: "ytm-tests-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = FileStore(directory: directory)
            let folder = store.downloads.appending(path: "Audio", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for id in ["a", "b", "c", "d"] { try Data("audio".utf8).write(to: folder.appending(path: "\(id)-251")) }
            try index?.write(to: directory.appending(path: "downloads.json"))
            try recent?.write(to: directory.appending(path: "downloads-recent.json"))
            let rig = Rig(store: store)
            await rig.player.downloads.load()
            await rig.yieldToTasks()
            // Queues behind the downloader's sweep
            await rig.player.downloads.refreshSaved()
            let audio = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
            try await check(rig.player.downloads, store, audio.map { String($0.prefix(1)) }.sorted())
        }
    }

    /// Each save of songs finishing, one removed and had again, with the songs held after it
    private func savesOfASession() -> [(files: SavedPair, songs: [String])] {
        let directory = URL.temporaryDirectory.appending(path: "ytm-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let rig = Rig(store: store)
        let downloads = rig.player.downloads
        var saves: [(files: SavedPair, songs: [String])] = []
        func saved(_ songs: String...) {
            // Waits for the queued save
            #expect(store.exists(.downloads))
            #expect(downloads.index.songs.keys.sorted() == songs)
            saves.append((SavedPair(directory), songs))
        }
        downloads.index = DownloadIndex(songs: ["a": downloaded(song("a"))], singles: songs("a", "b", "c", "d"))
        downloads.saveNow()
        saved("a")
        downloads.recordDownloadedSong(downloaded(song("b")), for: "b")
        downloads.saveRecent()
        saved("a", "b")
        downloads.recordDownloadedSong(downloaded(song("c")), for: "c")
        downloads.saveRecent()
        saved("a", "b", "c")
        downloads.remove(song("b"))
        saved("a", "c")
        downloads.recordDownloadedSong(downloaded(song("d")), for: "d")
        downloads.saveRecent()
        saved("a", "c", "d")
        downloads.download(song("b"))
        // Waits for its save, as one still queued is skipped for the next, which then writes the whole index
        #expect(store.exists(.downloads))
        downloads.recordDownloadedSong(downloaded(song("b")), for: "b")
        downloads.saveRecent()
        saved("a", "b", "c", "d")
        downloads.saveIfPending()
        saved("a", "b", "c", "d")
        return saves
    }

    @Test func aCrashBetweenAnyTwoWritesKeepsWhatWasSavedAndNothingRemoved() async throws {
        let saves = savesOfASession()
        #expect(saves.map { $0.files.recent != nil } == [false, true, true, false, true, true, false])
        #expect(saves[1].files.index == saves[0].files.index, "a finished song alone never rewrites the whole index")
        for (step, save) in saves.enumerated() {
            try await save.files.launched { downloads, _, audio in
                #expect(downloads.index.songs.keys.sorted() == save.songs, "after save \(step)")
                #expect(audio == save.songs, "their audio alone is kept")
            }
            // Every older list beside a newer index, the one a crash leaves as well as any stale one
            for older in saves[..<step] where older.files.recent != nil && older.files.index != save.files.index {
                var torn = save.files
                torn.recent = older.files.recent
                let alone = try olderSongs(save.files.index)
                try await torn.launched { downloads, _, _ in
                    #expect(downloads.index.songs.keys.sorted() == alone, "save \(step) beside an older list")
                }
            }
        }
    }

    /// As a version before `downloads-recent.json` reads the index
    private func olderSongs(_ index: Data?) throws -> [String] {
        struct Older: Decodable { let songs: [String: DownloadedSong] }
        let index = try #require(index)
        return try JSONDecoder().decode(Older.self, from: index).songs.keys.sorted()
    }

    @Test func downloadsAtRestAreWholeForOlderVersions() async throws {
        let saves = savesOfASession()
        let last = try #require(saves.last)
        #expect(last.files.recent == nil)
        #expect(try olderSongs(last.files.index) == last.songs)
        // One an older version wrote has no stamp, so a list left beside it says nothing
        let index = try #require(saves[2].files.index)
        var older = try #require(JSONSerialization.jsonObject(with: index) as? [String: Any])
        #expect(older.removeValue(forKey: "batch") != nil)
        var files = saves[2].files
        files.index = try JSONSerialization.data(withJSONObject: older)
        try await files.launched { downloads, _, _ in #expect(downloads.index.songs.keys.sorted() == ["a"]) }
    }

    @Test func aDamagedOrLockedRecentListDeletesNoAudioItMayName() async throws {
        let save = savesOfASession()[2]
        var files = save.files
        files.recent = nil
        try await files.launched { downloads, _, _ in #expect(downloads.index.songs.keys.sorted() == ["a"]) }

        files.recent = Data("not json".utf8)
        try await files.launched { downloads, store, audio in
            #expect(downloads.index.songs.keys.sorted() == ["a"])
            #expect(audio == ["a", "b", "c", "d"], "adopted again as its songs download, not deleted")
            downloads.saveNow()
            #expect(!store.exists(.recentDownloads), "the next whole save replaces it")
        }

        let saved = String(decoding: try #require(save.files.index), as: UTF8.self)
        let (store, index, _) = try storeWithIndex(saved, songs: ["a", "b", "c"])
        let directory = index.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recent = directory.appending(path: "downloads-recent.json")
        try save.files.recent?.write(to: recent)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: recent.path(percentEncoded: false))
        let downloads = Rig(store: store).player.downloads
        await downloads.load()
        #expect(downloads.downloadedTracks == nil && downloads.indexHeld)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: recent.path(percentEncoded: false))
        await downloads.loadIndex()
        #expect(downloads.index.songs.keys.sorted() == ["a", "b", "c"])
        #expect(!store.exists(.recentDownloads), "joined back into the index")
    }

    @Test func manyFinishedSongsAreWrittenIntoTheIndex() {
        let rig = Rig()
        let downloads = rig.player.downloads
        let many = (0...RecentDownloads.limit).map { song("s\($0)") }
        downloads.index.singles = many
        downloads.saveNow()
        #expect(rig.store.exists(.downloads))
        for track in many.dropLast() { downloads.recordDownloadedSong(downloaded(track), for: track.id) }
        downloads.saveRecent()
        #expect(rig.store.exists(.recentDownloads))
        #expect(rig.store.load(DownloadIndex.self, from: .downloads)?.songs.isEmpty == true)
        downloads.recordDownloadedSong(downloaded(many[RecentDownloads.limit]), for: many[RecentDownloads.limit].id)
        downloads.saveRecent()
        #expect(!rig.store.exists(.recentDownloads))
        #expect(rig.store.load(DownloadIndex.self, from: .downloads)?.songs.count == many.count)
    }

    @Test func leavingWritesTheIndexWholeAfterAnUnsavedChange() {
        let rig = Rig()
        let downloads = rig.player.downloads
        downloads.index.singles = songs("a", "b")
        downloads.saveNow()
        #expect(rig.store.exists(.downloads))
        downloads.recordDownloadedSong(downloaded(song("a")), for: "a")
        downloads.saveRecent()
        #expect(rig.store.exists(.recentDownloads))
        // As a sync cancelled before its own save
        downloads.index.collectionsSynced = .now
        downloads.saveIfPending()
        #expect(!rig.store.exists(.recentDownloads))
        #expect(rig.store.load(DownloadIndex.self, from: .downloads)?.songs.keys.sorted() == ["a"])
    }

    @Test func aFailedWholeSaveIsWrittenWholeNextTime() throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // A file where the folder goes fails every write
        try Data().write(to: directory)
        let store = FileStore(directory: directory)
        let downloads = Rig(store: store).player.downloads
        downloads.index.singles = songs("a", "b")
        downloads.saveNow()
        #expect(!store.exists(.downloads))
        try FileManager.default.removeItem(at: directory)
        downloads.recordDownloadedSong(downloaded(song("a")), for: "a")
        downloads.saveRecent()
        #expect(!store.exists(.recentDownloads))
        #expect(store.load(DownloadIndex.self, from: .downloads)?.songs.keys.sorted() == ["a"])
    }

    @Test func anAudioFolderThatWontListIsNeverReadAsEmpty() async throws {
        let (store, index, file) = try storeWithIndex("")
        defer { try? FileManager.default.removeItem(at: index.deletingLastPathComponent()) }
        store.save(DownloadIndex(songs: ["a": downloaded(song("a")), "b": downloaded(song("b"))], singles: songs("a", "b")), to: .downloads)
        let folder = file.deletingLastPathComponent().path(percentEncoded: false)
        // Its files can be opened but not listed
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        #expect(throws: (any Error).self) { try FileManager.default.contentsOfDirectory(atPath: folder) }
        let rig = Rig(store: store)
        await rig.player.downloads.load()
        await rig.yieldToTasks()
        await rig.player.downloads.refreshSaved()
        #expect(rig.player.downloads.index.songs.keys.sorted() == ["a"], "b's audio is truly gone")
        #expect(file.exists)
    }

    @Test func aDownloadedSongPlaysItsFileWithoutAskingYouTube() async {
        let rig = await started()
        rig.player.downloads.index.singles = [song("a")]
        rig.player.downloads.index.songs = ["a": downloaded(song("a"))]
        rig.player.play(songs("a"))
        await rig.settle()
        #expect(rig.playing?.url.isFileURL == true)
        #expect(rig.playing?.cacheKey == "a-251")
        #expect(!rig.music.calls.contains { $0.hasSuffix(" a") && ($0.hasPrefix("stream") || $0.hasPrefix("premium")) })
    }

    @Test func aSongLinkStartsWhereItSaysDownloadedOrNot() async {
        let offline = await started()
        offline.player.downloads.index.songs = ["a": downloaded(song("a"))]
        await offline.player.play(songId: "a", at: 30)
        await offline.settle()
        #expect(offline.player.current?.id == "a" && offline.player.currentTime == 30)

        let online = await started()
        online.music.set { $0.radios["a"] = songs("a", "b") }
        await online.player.play(songId: "a", at: 30)
        await online.settle()
        #expect(online.player.current?.id == "a" && online.player.currentTime == 30, "not before the radio replaces the queue")

        let plain = await started()
        plain.music.set { $0.radios["a"] = songs("a", "b") }
        await plain.player.play(songId: "a")
        await plain.settle()
        #expect(plain.player.current?.id == "a" && plain.player.currentTime == 0 && plain.audio.seeks.isEmpty)
    }

    @Test func aRemovedDownloadIsAskedForAgainNotPlayedFromItsOldFile() async {
        let rig = await started()
        let downloads = rig.player.downloads
        downloads.index.singles = [song("a")]
        downloads.index.songs = ["a": downloaded(song("a"))]
        rig.player.play(songs("a"))
        await rig.settle()
        downloads.remove(song("a"))
        rig.player.play(songs("a"))
        await rig.settle()
        #expect(rig.playing?.url.isFileURL == false)
        #expect(rig.music.calls.contains("stream a"))
    }

    @Test func smartPicksTakeFromEachListInTurnOncePerSong() {
        let picks = Downloads.interleave([songs("a", "b", "c"), songs("x", "a", "y")], count: 4)
        #expect(picks.map(\.id) == ["a", "x", "b", "c"])
    }

    @Test func aCollectionWithAFailedSongIsIncompleteNotDownloaded() {
        let downloads = Rig().player.downloads
        let (a, b, c) = (song("a"), song("b"), song("c"))
        downloads.follow(online: true, metered: false)
        downloads.index.collections = [DownloadedCollection(route: .album("MPRE"), title: "Album", subtitle: "", thumbnail: nil, tracks: [a, b, c])]
        downloads.index.songs = ["a": downloaded(a)]
        downloads.failed = ["b": "Not available"]
        #expect(downloads.state(of: .album("MPRE")) == .downloading(1.0 / 3), "c is still on its way")
        downloads.index.songs["c"] = downloaded(c)
        #expect(downloads.state(of: .album("MPRE")) == .incomplete, "nothing left but the failed song")
    }

    @Test func aClearedFailureLeavesTheListUntilItIsRetried() {
        let downloads = Rig().player.downloads
        let (a, b) = (song("a"), song("b"))
        downloads.index.collections = [DownloadedCollection(route: .album("MPRE"), title: "Album", subtitle: "", thumbnail: nil, tracks: [a, b])]
        downloads.index.songs = ["a": downloaded(a)]
        downloads.failed = ["b": "Not available"]
        #expect(!downloads.canRemove("b"), "the album holds it")
        downloads.clearFailure(of: "b")
        #expect(downloads.page?.sections.map(\.title) == ["Songs", "Albums and playlists"])
        #expect(downloads.state(of: .album("MPRE")) == .incomplete, "still part of the album, still failed")
        downloads.resume()
        downloads.failed["b"] = "Not available"
        #expect(downloads.page?.sections.map(\.title).contains(Downloads.failedTitle) == true, "failing again after the retry lists it again")
    }

    @Test func failuresGetAShortReason() {
        #expect(Downloads.shortReason(for: YTMError(.unplayable, "")) == "Not available")
        #expect(Downloads.shortReason(for: AudioFailure.refused) == "Refused by YouTube")
        #expect(Downloads.shortReason(for: YTMError(.refused, "")) == "Refused by YouTube")
        #expect(Downloads.shortReason(for: AudioFailure.damaged) == "Damaged file")
        #expect(Downloads.shortReason(for: CocoaError(.fileReadUnknown)) == "Something went wrong")
    }

    @Test func aStepRedrawsOnlyWhatShowsThatSong() {
        let downloads = Rig().player.downloads
        let (a, b, c) = (song("a"), song("b"), song("c"))
        downloads.follow(online: true, metered: false)
        downloads.index.singles = [a, b]
        downloads.index.collections = [DownloadedCollection(route: .album("MPRE"), title: "Album", subtitle: "", thumbnail: nil, tracks: [b, c])]
        let (boxA, boxB) = (DownloadProgress(), DownloadProgress())
        downloads.progress = ["a": boxA, "b": boxB]
        let (songB, album) = (ObservedChange(), ObservedChange())
        withObservationTracking { _ = downloads.state(of: "b") } onChange: { songB.mark() }
        withObservationTracking { _ = downloads.state(of: .album("MPRE")) } onChange: { album.mark() }

        boxA.fraction = 0.5
        #expect(!songB.happened && !album.happened, "a's step reaches neither b nor an album without it")
        boxB.fraction = 0.5
        #expect(songB.happened && album.happened)
        #expect(downloads.state(of: .album("MPRE")) == .downloading(0.25))
    }

    @Test func aKeptAlbumTallyStillFollowsFinishedSongs() {
        let downloads = Rig().player.downloads
        let (a, b) = (song("a"), song("b"))
        downloads.index.collections = [DownloadedCollection(route: .album("MPRE"), title: "Album", subtitle: "", thumbnail: nil, tracks: [a, b])]
        downloads.index.songs = ["a": downloaded(a)]
        _ = downloads.state(of: .album("MPRE"))
        let change = ObservedChange()
        withObservationTracking { _ = downloads.state(of: .album("MPRE")) } onChange: { change.mark() }

        downloads.index.songs["b"] = downloaded(b)
        #expect(change.happened, "read from the kept tally, yet still observing the index")
        #expect(downloads.state(of: .album("MPRE")) == .downloaded)
    }

    @Test func theDownloadsPageFollowsFinishedAndFailedSongs() {
        let downloads = Rig().player.downloads
        let (a, b) = (song("a"), song("b"))
        downloads.index.singles = [a, b]
        #expect(downloads.page?.headerTracks.map(\.id) == ["a", "b"], "both on their way")
        downloads.index.songs = ["a": downloaded(a)]
        #expect(downloads.page?.headerTracks.map(\.id) == ["a"])
        #expect(downloads.page?.sections.count == 2)
        downloads.failed = ["b": "Not available"]
        #expect(downloads.page?.sections.map(\.title) == ["Songs", Downloads.failedTitle], "a failed song is listed apart, not as on its way")
        #expect(downloads.failure(of: "b") == "Not available")
        downloads.remove(song("b"))
        #expect(downloads.failure(of: "b") == nil, "only wanted songs say why they failed")
    }

    @Test func aSongSavedWhilePlayingCanBeRemovedUnlessItIsPlaying() {
        let rig = Rig()
        let downloads = rig.player.downloads
        for id in ["a", "b"] { rig.history.record(song(id)) }
        rig.player.current = song("a")
        downloads.keepSaved(["a-251", "b-251", "b-140"])
        rig.player.removeSaved(song("a"))
        #expect(rig.audio.removedCopies.isEmpty, "the playing song keeps its copy")
        rig.player.removeSaved(song("b"))
        #expect(rig.audio.removedCopies == ["b-251", "b-140"])
        #expect(downloads.page?.headerTracks.map(\.id) == ["a"])
    }

    @Test func songsSavedWhilePlayingShowUnlessDownloaded() {
        let rig = Rig()
        let downloads = rig.player.downloads
        for id in ["a", "b-c", "d"] { rig.history.record(song(id)) }
        downloads.keepSaved(["b-c-251", "d-140", "x-251"])
        #expect(downloads.page?.headerTracks.map(\.id) == ["d", "b-c"], "played ones only, newest first, a page of their own")
        #expect(downloads.page?.header?.meta == "")
        downloads.index.singles = [song("d")]
        guard case .tracks(let saved)? = downloads.page?.sections.last else {
            Issue.record("no saved section")
            return
        }
        #expect(saved.tracks.map(\.id) == ["b-c"], "a song on its way isn't listed twice")
        downloads.index.songs = ["d": downloaded(song("d"))]
        downloads.remove(song("d"))
        #expect(downloads.page?.headerTracks.map(\.id) == ["b-c"], "its cache copy went with the download")
    }

    @Test func aSongThatFailedWithARemovedPlaylistCanBeDownloadedOnItsOwn() {
        let downloads = Rig().player.downloads
        downloads.failed = ["a": "Not available"]
        downloads.download(song("a"))
        #expect(downloads.index.singles.map(\.id) == ["a"])
        #expect(downloads.failed.isEmpty)
    }

    @Test func manyPickedSongsDownloadInOneGo() async {
        let rig = Rig()
        let downloads = rig.player.downloads
        downloads.index.singles = [song("b"), song("d")]
        downloads.failed = ["b": "Not available"]
        var toasts = rig.player.toasts.makeAsyncIterator()
        downloads.download(songs("a", "b", "a", "c", "d"))
        #expect(downloads.index.singles.map(\.id) == ["a", "c", "b", "d"], "new ones lead in the order picked, each once")
        #expect(downloads.failed.isEmpty, "the failed one is tried again")
        #expect(await toasts.next() == "3 songs will download once you're online", "one toast, not counting the one already on its way")
        downloads.remove(songs("a", "d"))
        #expect(downloads.index.singles.map(\.id) == ["c", "b"])
    }

    @Test func downloadsLeaveThePremiumCountersAlone() async throws {
        let music = FakeMusic()
        music.set { $0.signedIn = true }
        let chooser = StreamChooser(music: music)
        for id in ["a", "b", "c", "d"] {
            _ = try await chooser.resolve(videoId: id, wantPremium: true, signedIn: true, quality: .high, counting: false)
        }
        #expect(chooser.status == .unknown, "music videos without Premium formats don't mark the account as without it")
    }

    @Test func adoptsCompletePlayCacheCopyWithZeroPlayerCalls() async throws {
        let rig = await started()
        try rig.cache("a", asked: StreamAsk(quality: .normal, premiumPath: false))
        let adopted = ObservedChange()
        rig.player.downloads.adoptCached = { key, length in
            if key == "a-251", length == 1000 {
                adopted.mark()
                return true
            }
            return false
        }
        rig.player.downloads.download(song("a"))
        try await waitFor { !rig.player.downloads.isActive }
        #expect(adopted.happened)
        #expect(rig.player.downloads.state(of: "a") == .downloaded)
        #expect(!rig.music.calls.contains { $0.hasPrefix("stream") || $0.hasPrefix("premium") }, "adopted with 0 /player calls")
    }

    @Test func dailyRefreshSkipsImmutableAlbumsAndIsolatesBrokenPlaylists() async {
        let rig = await started()
        let downloads = rig.player.downloads
        let album = Route.album("ALB1")
        let healthy = Route.playlist("PLgood")
        let broken = Route.playlist("PLbad")
        downloads.index.collections = [
            DownloadedCollection(route: album, title: "Album", subtitle: "", thumbnail: nil, tracks: songs("a")),
            DownloadedCollection(route: healthy, title: "Good", subtitle: "", thumbnail: nil, tracks: songs("b")),
            DownloadedCollection(route: broken, title: "Bad", subtitle: "", thumbnail: nil, tracks: songs("c")),
        ]
        rig.music.set { $0.radios["PLgood"] = songs("b", "b2") }
        downloads.refreshIfDue()
        await downloads.refreshing?.value

        #expect(!rig.music.calls.contains("page ALB1"), "immutable albums never re-sync")
        #expect(rig.music.calls.filter { $0 == "playlist PLgood" }.count == 1)
        #expect(rig.music.calls.filter { $0 == "playlist PLbad" }.count == 1)

        // Simulate 2 hours passing: only the broken playlist is due, healthy stays fresh for 24h
        #expect(downloads.collectionSynced[broken] != nil, "or it would be due at every check")
        downloads.collectionSynced = downloads.collectionSynced.mapValues { $0.addingTimeInterval(-2 * 60 * 60) }
        rig.music.set { $0.calls = [] }
        downloads.refreshIfDue()
        await downloads.refreshing?.value
        let syncCalls = rig.music.calls.filter { !$0.hasPrefix("stream ") }
        #expect(syncCalls == ["stamp PLbad", "playlist PLbad"], "broken playlist retries alone without forcing healthy ones")
    }

    @Test func aSyncDatedAheadOfAClockPutBackIsDueAgain() async throws {
        let rig = await started()
        let downloads = rig.player.downloads
        let mix = Route.playlist("RDmix")
        downloads.index.collections = [DownloadedCollection(route: mix, title: "", subtitle: "", thumbnail: nil, tracks: songs("a"))]
        downloads.collectionSynced[mix] = .now + 3 * 24 * 60 * 60
        rig.music.set { $0.radios["RDmix"] = songs("a", "b") }
        downloads.refreshIfDue()
        await downloads.refreshing?.value
        #expect(rig.music.calls.contains("playlist RDmix"))
        #expect(try #require(downloads.collectionSynced[mix]) <= .now)
    }

    @Test func onlyAPlaylistChangedOnYouTubeLoadsWholeAsTheAppReturns() async {
        let rig = await started()
        let downloads = rig.player.downloads
        let mix = Route.playlist("RDmix")
        for route in [Route.playlist("PL1"), .playlist("PL2"), mix] {
            downloads.index.collections.append(DownloadedCollection(route: route, title: "", subtitle: "", thumbnail: nil, tracks: songs("a")))
        }
        rig.music.set { for id in ["PL1", "PL2", "RDmix"] { $0.radios[id] = songs("a") } }
        func calls(after change: () -> Void) async -> [String] {
            rig.music.set { $0.calls = [] }
            change()
            while let refresh = downloads.refreshing { await refresh.value }
            return rig.music.calls.filter { $0.hasPrefix("stamp ") || $0.hasPrefix("playlist ") }.sorted()
        }
        _ = await calls { downloads.refreshIfDue() }

        #expect(await calls { downloads.resume() }.isEmpty, "Control Centre closing asks nothing")
        #expect(await calls { downloads.setOnScreen(true); downloads.resume() } == ["stamp PL1", "stamp PL2"], "unchanged, so none load")

        rig.music.set { $0.radios["PL2"] = songs("a", "b") }
        #expect(await calls { downloads.download(song("b")) } == ["playlist PL2", "stamp PL1", "stamp PL2"])
        #expect(downloads.index.collections[1].tracks.map(\.id) == ["a", "b"], "the song downloaded is in its playlist at once")
    }

    /// Downloads holding one playlist, `PL`, already checked against YouTube
    private func holding(_ held: [Track], stamp: PlaylistStamp? = nil) async -> (Rig, Downloads) {
        let rig = await started()
        let downloads = rig.player.downloads
        downloads.index.collections = [
            DownloadedCollection(route: .playlist("PL"), title: "", subtitle: "", thumbnail: nil, tracks: held, stamp: stamp),
        ]
        downloads.collectionSynced[.playlist("PL")] = .now
        rig.music.set { $0.calls = [] }
        return (rig, downloads)
    }

    @Test func editsMadeInLilyReachADownloadedPlaylistAtOnce() async {
        let stamp = PlaylistStamp(ids: ["a"], count: 1)
        let (rig, downloads) = await holding(songs("a"), stamp: stamp)
        downloads.add(songs("a"), to: .playlist("PL"))
        #expect(downloads.index.collections[0].stamp == stamp, "nothing changed")
        downloads.add(songs("a", "b", "c", "d"), to: .playlist("PL"))
        #expect(downloads.index.collections[0].tracks.map(\.id) == ["a", "b", "c", "d"], "each once")
        #expect(downloads.index.collections[0].stamp == nil)

        // The page has a's removal, c's still under its Undo, and never had d
        downloads.update(.playlist("PL"), to: songs("b"), removing: songs("a"))
        #expect(downloads.index.collections[0].tracks.map(\.id) == ["b", "c", "d"], "only what YouTube removed goes")
        #expect(downloads.refreshing == nil)

        downloads.download(song("e"))
        #expect(downloads.refreshing == nil, "just edited, so YouTube's answer may be older")
        #expect(!rig.music.calls.contains("stamp PL"))
    }

    @Test func aPlaylistYouTubeAlreadyAgreesWithIsNotLoaded() async {
        let (rig, downloads) = await holding(songs("a", "b"))
        rig.music.set { $0.radios["PL"] = songs("a", "b") }
        downloads.checksPlaylists = true
        downloads.refreshIfDue()
        await downloads.refreshing?.value
        #expect(rig.music.calls.filter { $0.hasSuffix(" PL") } == ["stamp PL"])
        #expect(downloads.index.collections[0].stamp == PlaylistStamp(ids: ["a", "b"], count: 2))
        #expect(!PlaylistStamp(ids: ["a", "b"], count: 3).matches(songs("a", "b")), "one more past the first batch")
        #expect(!PlaylistStamp(ids: ["a", "b"], count: nil).matches(songs("a", "b")))
    }

    @Test func aPlaylistCutShortAddsToItsDownloadAndRemovesNothing() async {
        let (rig, downloads) = await holding(songs("a", "b", "c", "d"))
        for id in ["a", "b", "c", "d"] { downloads.index.songs[id] = downloaded(song(id)) }
        (downloads.index.collections[0].kept, downloads.index.collections[0].unlisted) = (["d"], 1)
        rig.music.set {
            $0.radios["PL"] = songs("new", "a")
            $0.cutShort = ["PL"]
        }
        downloads.collectionSynced[.playlist("PL")] = .distantPast
        downloads.refreshIfDue()
        await downloads.refreshing?.value
        #expect(downloads.index.collections[0].tracks.map(\.id) == ["new", "a", "b", "c", "d"])
        #expect(downloads.index.collections[0].kept == ["d"] && downloads.index.collections[0].unlisted == 1)
        #expect(["a", "b", "c", "d"].allSatisfy { downloads.index.songs[$0] != nil }, "every song is still on the phone")

        rig.music.set { $0.cutShort = [] }
        downloads.collectionSynced[.playlist("PL")] = .distantPast
        downloads.refreshIfDue()
        await downloads.refreshing?.value
        #expect(downloads.index.collections[0].tracks.map(\.id) == ["new", "a"], "a whole list still removes")
    }

    @Test func aNewDownloadCutShortKeepsWhatCame() async {
        let rig = await started()
        rig.music.set {
            $0.radios["PL"] = songs("a", "b")
            $0.cutShort = ["PL"]
        }
        await rig.player.downloads.download(Card(kind: .playlist, id: "PL", title: "List"))
        #expect(rig.player.downloads.index.collections.first?.tracks.map(\.id) == ["a", "b"])
    }

    @Test func anEditMadeDuringASyncIsNotUndoneByIt() async throws {
        let (rig, downloads) = await holding(songs("a"))
        rig.music.set {
            $0.radios["PL"] = songs("a", "c")
            $0.held = ["playlist PL"]
        }
        downloads.checksPlaylists = true
        downloads.refreshIfDue()
        try await waitFor { rig.music.calls.contains("playlist PL") }
        downloads.add(songs("b"), to: .playlist("PL"))
        rig.music.release("playlist PL")
        await downloads.refreshing?.value
        #expect(downloads.index.collections[0].tracks.map(\.id) == ["a", "b"], "the older answer is dropped")
    }

    @Test func manyPlaylistsChangedAtOnceAreAnnouncedOnce() async {
        let rig = await started()
        let downloads = rig.player.downloads
        // All on the phone, so nothing but the sync itself touches the index
        var index = DownloadIndex(songs: Dictionary(uniqueKeysWithValues: songs("a", "b", "c", "d", "e").map { ($0.id, downloaded($0)) }))
        let held = [("from", songs("a", "b")), ("to", songs("c")), ("failed", songs("d")), ("edited", songs("e"))]
        index.collections = held.map { DownloadedCollection(route: .playlist($0.0), title: "", subtitle: "", thumbnail: nil, tracks: $0.1) }
        downloads.index = index
        rig.music.set { $0.radios = ["from": songs("a"), "to": songs("b", "c"), "edited": songs("e", "d")] }
        downloads.refreshIfDue()
        // Lands before the refresh asks YouTube, as nothing has suspended yet
        downloads.add(songs("a"), to: .playlist("edited"))
        let revision = downloads.revision
        await downloads.refreshing?.value

        #expect(downloads.revision == revision + 1, "worked out afresh once, not once per playlist")
        #expect(downloads.index.collections.map { $0.tracks.map(\.id) } == [["a"], ["b", "c"], ["d"], ["e", "a"]])
        #expect(downloads.index.collectionsSynced == nil, "one failed and one was edited here")
        #expect(downloads.wanted.map(\.id) == ["a", "b", "c", "d", "e"])
        #expect(downloads.state(of: "b") == .downloaded, "it only moved to another playlist")
    }

    @Test func aSongYouTubeGreysOutStaysButOneRemovedGoes() {
        func list(_ tracks: [Track]) -> DownloadedCollection {
            DownloadedCollection(route: .playlist("PL"), title: "", subtitle: "", thumbnail: nil, tracks: tracks)
        }
        let onPhone = ["a": downloaded(song("a")), "b": downloaded(song("b")), "c": downloaded(song("c"))]
        var held = list(songs("a", "b", "c"))
        held.sync(songs("a", "b", "c"), stamp: PlaylistStamp(ids: ["a", "b", "c"], count: 3), songs: onPhone)
        for sync in 1...2 {
            held.sync(songs("a", "c"), stamp: PlaylistStamp(ids: ["a", "c"], count: 3), songs: onPhone)
            #expect(held.tracks.map(\.id) == ["a", "c", "b"], "b is still counted, sync \(sync)")
        }
        held.sync(songs("a"), stamp: nil, songs: onPhone)
        #expect(held.tracks.map(\.id) == ["a", "b"], "without a count, nothing more is kept")
        held.sync(songs("a", "c"), stamp: PlaylistStamp(ids: ["a", "c"], count: 3), songs: onPhone)
        held.sync(songs("a"), stamp: PlaylistStamp(ids: ["a"], count: 2), songs: onPhone)
        #expect(held.tracks.map(\.id) == ["a", "b"], "c was removed, and b's place in the count doesn't save it")
        held.sync(songs("a"), stamp: PlaylistStamp(ids: ["a"], count: 1), songs: onPhone)
        #expect(held.tracks.map(\.id) == ["a"], "b was removed too")

        var back = list(songs("a", "b", "c"))
        for answer in [songs("a", "b", "c"), songs("a", "c"), songs("a", "b")] {
            back.sync(answer, stamp: PlaylistStamp(ids: answer.map(\.id), count: 3), songs: onPhone)
        }
        #expect(back.tracks.map(\.id) == ["a", "b", "c"], "b came back as c greyed out")

        var first = list(songs("a", "b"))
        first.sync(songs("a"), stamp: PlaylistStamp(ids: ["a"], count: 3), songs: onPhone)
        #expect(first.tracks.map(\.id) == ["a"], "nothing says the first load's uncounted songs are the one gone")

        var short = list(songs("a", "b", "d"))
        short.sync(songs("a", "b", "d"), stamp: PlaylistStamp(ids: ["a", "b", "d"], count: 3), songs: onPhone)
        short.sync(songs("a"), stamp: PlaylistStamp(ids: ["a"], count: 3), songs: onPhone)
        #expect(short.tracks.map(\.id) == ["a", "b"], "d never downloaded, so it isn't waited for")
    }

    @Test func likedMusicStaysWithTheAccountItCameFrom() async {
        let rig = await started()
        let downloads = rig.player.downloads
        let (mine, theirs) = (Account(name: "Same", handle: "@mine"), Account(name: "Same", handle: "@theirs"))
        func sync(as account: Account?, finding liked: [Track]) async -> [String] {
            rig.music.set { $0.radios["LM"] = liked }
            rig.settings.value.account = account
            downloads.checksPlaylists = true
            downloads.refreshIfDue()
            while let refresh = downloads.refreshing { await refresh.value }
            return downloads.index.collections[0].tracks.map(\.id)
        }
        // Saved before downloads had an owner
        downloads.index.collections = [
            DownloadedCollection(route: .likedSongs, title: "", subtitle: "", thumbnail: nil, tracks: songs("a", "b")),
        ]
        downloads.collectionSynced[.likedSongs] = .now
        #expect(await sync(as: nil, finding: songs("x", "y")) == ["a", "b"], "signed out, nobody takes it over")
        #expect(await sync(as: mine, finding: songs("c", "a", "b")) == ["c", "a", "b"])
        #expect(downloads.index.collections[0].owner == mine)

        for account in [theirs, nil] {
            #expect(await sync(as: account, finding: songs("x", "a", "b")) == ["c", "a", "b"])
            downloads.rated(song("x"), .like)
            #expect(downloads.index.collections[0].tracks.map(\.id) == ["c", "a", "b"], "nor do their likes land in it")
        }
        #expect(downloads.state(of: .likedSongs) != .none, "signed out, it's still on the phone")
        rig.settings.value.account = theirs
        #expect(downloads.state(of: .likedSongs) == .none, "they can download their own")
        #expect(await sync(as: mine, finding: songs("d", "c", "a", "b")) == ["d", "c", "a", "b"], "in step again once back")
        let renamed = Account(name: "Same", handle: "@renamed")
        downloads.accountRenamed(from: mine, to: renamed)
        rig.settings.value.account = renamed
        #expect(downloads.index.collections[0].owner == renamed, "a new handle is no switch")
        downloads.rated(song("e"), .like)
        #expect(downloads.index.collections[0].tracks.first?.id == "e")

        #expect(downloads.page?.sections.count == 2, "songs, and the list")
        rig.settings.value.account = theirs
        #expect(downloads.page?.sections.count == 1, "another account's list isn't shown")
        rig.music.set { $0.radios["LM"] = songs("x") }
        await downloads.download(Card(kind: .playlist, id: "LM", title: "Liked music"))
        #expect(downloads.index.collections.map(\.owner) == [theirs] && downloads.index.collections[0].tracks.map(\.id) == ["x"])
    }

    @Test func downloadingAPartlyLoadedPageContinuesWithoutRefetchingBatchOne() async {
        let rig = await started()
        rig.music.set { $0.playlistBatches["PL"] = [songs("a", "b"), songs("c", "d")] }
        let page = Page(
            header: PageHeader(title: "List", playlistId: "PL"),
            sections: [.tracks(TrackSection(title: "", tracks: songs("a", "b"), mode: .section))],
            more: .tracks(token: "PL#1")
        )
        await rig.player.downloads.download(page, from: .playlist("PL"))
        #expect(rig.player.downloads.index.collections.first?.tracks.map(\.id) == ["a", "b", "c", "d"])
        #expect(!rig.music.calls.contains("playlist PL"), "batch 1 not refetched")
        #expect(rig.music.calls.filter { $0.hasPrefix("more") } == ["more PL#1"])
    }

    @Test func backgroundDownloadedLyricsSkipLowDataMode() async {
        let rig = await started()
        let downloads = rig.player.downloads
        rig.music.set { $0.lyrics["a"] = Lyrics(lines: ["la"]) }
        downloads.index.singles = [song("a")]
        downloads.index.songs = ["a": downloaded(song("a"))]
        downloads.setOnScreen(true)
        downloads.follow(online: true, metered: false, constrained: true)
        downloads.reconcile()
        await rig.yieldToTasks()
        #expect(downloads.lyrics.loading == nil)
        #expect(!rig.music.calls.contains("lyrics a"), "gated off in Low Data Mode")

        downloads.follow(online: true, metered: false, constrained: false)
        while let pass = downloads.lyrics.loading { await pass.value }
        #expect(rig.music.calls.contains("lyrics a"), "resumes once Low Data Mode turns off")
    }

    @Test func keptArtworkPreservesExistingDownloadedSongThumbnails() {
        let downloads = Rig().player.downloads
        var older = song("a")
        older.thumbnail = "https://lh3.googleusercontent.com/old-art=w544-h544"
        var synced = song("a")
        synced.thumbnail = "https://lh3.googleusercontent.com/new-art=w544-h544"
        downloads.index.collections = [
            DownloadedCollection(route: .playlist("PL"), title: "List", subtitle: "", thumbnail: nil, tracks: [synced]),
        ]
        downloads.index.songs = ["a": downloaded(older)]

        #expect(downloads.keptArtwork.contains("https://lh3.googleusercontent.com/old-art=w544-h544"))
        #expect(downloads.keptArtwork.contains("https://lh3.googleusercontent.com/new-art=w544-h544"))
    }

    @Test func collectionSyncToleratesACorruptEntry() async throws {
        let downloads = Rig().player.downloads
        let syncedAt = Date(timeIntervalSince1970: 1_700_000_000)
        downloads.index.collections = [
            DownloadedCollection(route: .playlist("PLgood"), title: "Good", subtitle: "", thumbnail: nil, tracks: songs("a")),
        ]
        downloads.collectionSynced = [.playlist("PLgood"): syncedAt]
        downloads.saveCollectionSync()
        _ = await Downloads.readCollectionSync(from: downloads.collectionSyncFile)

        let data = try Data(contentsOf: downloads.collectionSyncFile)
        var entries = try #require(JSONSerialization.jsonObject(with: data) as? [Any])
        entries.append(["route": 123, "syncedAt": "corrupt"])
        try JSONSerialization.data(withJSONObject: entries).write(to: downloads.collectionSyncFile)

        let read = await Downloads.readCollectionSync(from: downloads.collectionSyncFile)
        #expect(read.count == 1)
        let recovered = try #require(read[.playlist("PLgood")])
        #expect(abs(recovered.timeIntervalSince(syncedAt)) < 0.01)
    }

    @Test func rapidLowDataModeToggleNeverClobbersNewerLyricsTask() async throws {
        let rig = await started()
        let downloads = rig.player.downloads
        rig.music.set {
            $0.lyrics["a"] = Lyrics(lines: ["la"])
            $0.held = ["lyrics a"]
        }
        downloads.index.singles = [song("a")]
        downloads.index.songs = ["a": downloaded(song("a"))]
        downloads.setOnScreen(true)
        downloads.reconcile()
        try await waitFor { rig.music.state.withLock { $0.waiting["lyrics a"] != nil } }
        let firstTask = try #require(downloads.lyrics.loading)

        // LDM turns on then off before firstTask unwinds -> superseded cleanly
        downloads.follow(online: true, metered: false, constrained: true)
        #expect(firstTask.isCancelled)
        downloads.follow(online: true, metered: false, constrained: false)
        let secondTask = try #require(downloads.lyrics.loading)
        #expect(secondTask != firstTask)

        // Lets the first go alone, as the second hasn't run yet and is held in its turn
        rig.music.release("lyrics a")
        rig.music.set { $0.held = ["lyrics a"] }
        await firstTask.value
        #expect(downloads.lyrics.loading == secondTask, "the first leaves the newer one in place")
        rig.music.release("lyrics a")
        await secondTask.value
        #expect(downloads.lyrics.saved == ["a"])
    }

    @Test(arguments: [false, true])
    func stoppingPartlyLoadedPlaylistDownloadHaltsPaginationAndEmitsNoErrorToast(batchFails: Bool) async throws {
        let rig = await started()
        rig.music.set {
            $0.playlistBatches["PL"] = [songs("a"), songs("b"), songs("c")]
            $0.held = ["more PL#1"]
            $0.failingBatches = batchFails ? ["PL#1"] : []
        }
        let page = Page(
            header: PageHeader(title: "List", playlistId: "PL"),
            sections: [.tracks(TrackSection(title: "", tracks: songs("a"), mode: .section))],
            more: .tracks(token: "PL#1")
        )
        let downloading = Task { await rig.player.downloads.download(page, from: .playlist("PL")) }
        try await waitFor { rig.music.calls.contains("more PL#1") }
        // User stops downloading mid-batch
        rig.player.downloads.remove(.playlist("PL"))
        rig.music.release("more PL#1")
        await downloading.value

        #expect(!rig.music.calls.contains("more PL#2"), "stops paginating after removal")
        #expect(rig.player.downloads.index.collections.isEmpty)
        // Confirm no failure toast was yielded (send a sentinel toast and confirm it arrives first)
        var toasts = rig.player.toasts.makeAsyncIterator()
        rig.player.say("sentinel")
        #expect(await toasts.next() == "sentinel", "no spurious error toast after stopping download")
    }

    @Test func albumsDoNotWriteCollectionSyncEntries() async {
        let rig = await started()
        let album = Page(
            header: PageHeader(title: "Album"),
            sections: [.tracks(TrackSection(title: "", tracks: songs("a"), mode: .section))],
            more: nil
        )
        await rig.player.downloads.download(album, from: .album("MPRE1"))
        #expect(rig.player.downloads.collectionSynced[.album("MPRE1")] == nil, "immutable albums skip collectionSynced")
        #expect(rig.player.downloads.index.collections.map(\.route) == [.album("MPRE1")])
    }

    @Test func dailyRefreshSyncsPlaylistsAndSkipsUnchangedAlbumArtwork() async {
        let rig = await started()
        let downloads = rig.player.downloads
        let albumArt = "https://lh3.googleusercontent.com/album-art=w544-h544"
        let listArt = "https://lh3.googleusercontent.com/list-art=w544-h544"
        downloads.keepCoversHook = { _, _ in [] }
        downloads.index.collections = [
            DownloadedCollection(route: .album("ALB1"), title: "Album", subtitle: "", thumbnail: albumArt, tracks: songs("a")),
            DownloadedCollection(route: .playlist("PL1"), title: "List 1", subtitle: "", thumbnail: listArt, tracks: songs("b")),
            DownloadedCollection(route: .playlist("PL2"), title: "List 2", subtitle: "", thumbnail: nil, tracks: songs("c")),
        ]
        downloads.collectionArtworkDue.removeAll()
        rig.music.set {
            $0.radios["PL1"] = songs("b", "b2")
            $0.radios["PL2"] = songs("c", "c2")
        }
        downloads.refreshIfDue()
        await downloads.refreshing?.value

        #expect(downloads.index.collections.first { $0.route == .playlist("PL1") }?.tracks.map(\.id) == ["b", "b2"])
        #expect(downloads.index.collections.first { $0.route == .playlist("PL2") }?.tracks.map(\.id) == ["c", "c2"])
        #expect(!downloads.collectionArtworkDue.contains(albumArt), "unchanged album thumbnail is not re-queued on playlist sync")
        #expect(downloads.collectionArtworkDue.contains(listArt), "a synced playlist's is, until it is kept")
    }

    @Test func removeAllCancelsInFlightRefresh() async throws {
        let rig = await started()
        let downloads = rig.player.downloads
        rig.settings.value.smartDownloads = true
        rig.history.record(song("a"))
        rig.music.set {
            $0.radios["a"] = songs("b", "c")
            $0.held = ["radio a"]
        }
        defer { rig.music.release("radio a") }
        downloads.refreshIfDue()
        let refreshTask = try #require(downloads.refreshing)
        try await waitFor { rig.music.calls.contains("radio a") }
        downloads.removeAll()
        #expect(downloads.refreshing == nil)
        #expect(refreshTask.isCancelled)
        rig.music.release("radio a")
        await refreshTask.value
        #expect(downloads.index.smart.isEmpty)
        #expect(downloads.index.smartRefreshed == nil)
    }

    @Test func playCacheAdoptionQueuesTrackedArtworkAndCancelsOnRemove() async throws {
        let rig = await started()
        let downloads = rig.player.downloads
        let art = "https://lh3.googleusercontent.com/adopted-art=w544-h544"
        var track = song("a")
        track.thumbnail = art
        try rig.cache("a", asked: StreamAsk(quality: .normal, premiumPath: false))
        downloads.adoptCached = { key, length in key == "a-251" && length == 1000 }

        let (startedArt, markStartedArt) = AsyncStream.makeStream(of: [String].self)
        let (cancelledArt, markCancelledArt) = AsyncStream.makeStream(of: Void.self)
        downloads.keepCoversHook = { covers, _ in
            markStartedArt.yield(covers)
            try? await Task.sleep(for: .seconds(60))
            if Task.isCancelled { markCancelledArt.yield() }
            return []
        }

        downloads.download(track)
        var startIter = startedArt.makeAsyncIterator()
        let asked = await startIter.next()
        #expect(asked == [art], "play-cache adoption routes artwork through the tracked artwork task")
        #expect(downloads.collectionArtworkTask != nil)

        downloads.remove(track)
        var cancelIter = cancelledArt.makeAsyncIterator()
        _ = await cancelIter.next()
        #expect(downloads.collectionArtworkTask == nil)
        #expect(downloads.collectionArtworkDue.isEmpty)
    }
}
