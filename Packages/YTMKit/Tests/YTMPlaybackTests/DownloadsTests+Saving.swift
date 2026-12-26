import Foundation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

extension DownloadsTests {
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
}
