import Foundation
import Testing
@testable import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct YourFilesTests {
    /// A file of four bytes, as nothing here reads it
    private func add(_ id: String, to rig: Rig, gain: Double? = -8) async throws {
        let source = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flac")
        try Data("fLaC".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let tags = FLACTags(title: "Song \(id)", artist: "Artist", album: nil, seconds: 200, bytes: 4, gain: gain)
        await rig.player.files.add([PickedFLAC(url: source, tags: tags, song: song(id))])
    }

    private func streamed(_ id: String, _ rig: Rig) -> Bool {
        rig.music.calls.contains { $0.hasSuffix(" \(id)") && ($0.hasPrefix("stream") || $0.hasPrefix("premium")) }
    }

    private func entry(_ id: String) -> YourFile {
        YourFile(track: song(id), bytes: 4, seconds: 200, loudness: nil, added: .now)
    }

    /// A store whose folder holds a copy for each of `ids`
    private func store(holding ids: [String]) throws -> (FileStore, folder: URL) {
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-tests-\(UUID().uuidString)"))
        let folder = store.files.appending(path: "Audio", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for id in ids {
            try Data("fLaC".utf8).write(to: folder.appending(path: id))
        }
        return (store, folder)
    }

    /// `files.json` beside the folder
    private func list(of folder: URL) -> URL {
        folder.deletingLastPathComponent().deletingLastPathComponent().appending(path: "files.json")
    }

    @Test func aFilePlaysAheadOfADownloadOfTheSameSong() async throws {
        let rig = await started()
        rig.player.downloads.index.singles = [song("a")]
        rig.player.downloads.index.songs = ["a": DownloadedSong(track: song("a"), stream: FakeMusic.stream("a"), added: .now)]
        try await add("a", to: rig)
        rig.player.play(songs("a"))
        await rig.settle()
        let item = try #require(rig.playing)
        #expect(item.url.isFileURL && rig.player.files.holds(item.url) && !rig.player.downloads.holds(item.url))
        #expect(item.cacheKey == "a-0" && item.loudnessDB == -4, "ReplayGain's -8 dB plays 4 dB down")
        #expect(rig.player.stream?.codec == .flac && rig.player.stream?.badge.hasPrefix("FLAC") == true)
        #expect(!streamed("a", rig), "its loudness was the file's own")
    }

    @Test func withoutReplayGainYouTubesLoudnessIsAskedOnce() async throws {
        let rig = await started()
        try await add("a", to: rig, gain: nil)
        #expect(rig.music.calls.filter { $0 == "stream a" }.count == 1)
        #expect(rig.player.files.stream(for: "a")?.loudnessDb == FakeMusic.stream("a").loudnessDb)
    }

    @Test func eachFileIsSavedBeforeItsLoudnessIsAsked() async throws {
        let rig = await started()
        rig.music.set { $0.held.insert("a") }
        let adding = Task { try await add("a", to: rig, gain: nil) }
        for _ in 0..<500 where !rig.music.calls.contains("stream a") {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(rig.store.load([String: YourFile].self, from: .files)?["a"].map { $0.loudness == nil } == true)
        rig.music.release("a")
        try await adding.value
        #expect(rig.store.load([String: YourFile].self, from: .files)?["a"]?.loudness == FakeMusic.stream("a").loudnessDb)
    }

    @Test func aSongWithAFilePlaysOffline() async throws {
        let rig = await started()
        try await add("a", to: rig, gain: nil)
        rig.player.downloads.follow(online: false, metered: false)
        rig.player.play(songs("b", "a"))
        await rig.settle()
        #expect(rig.player.current?.id == "a", "b skipped, a played")
        #expect(rig.playing?.url.isFileURL == true)
    }

    @Test func aRemovedFileStreamsAgain() async throws {
        let rig = await started()
        try await add("a", to: rig)
        rig.player.files.remove("a")
        rig.player.play(songs("a"))
        await rig.settle()
        #expect(rig.playing?.url.isFileURL == false && streamed("a", rig))
    }

    @Test func aFileThatFailsFallsBackToYouTubesStreamWithAWord() async throws {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        try await add("a", to: rig)
        #expect(await toasts.next() == "Added 1 songs")
        await rig.play(songs("a"))
        rig.player.handle(.failed(id: try #require(rig.playing).id, message: "Damaged."))
        await rig.settle()
        #expect(await toasts.next() == "Your file of “Song a” couldn't play")
        #expect(rig.playing?.url.isFileURL == false && streamed("a", rig))
    }

    @Test func aFileThatFailsStepsAsideForADownload() async throws {
        let rig = await started()
        rig.player.downloads.index.singles = [song("a")]
        rig.player.downloads.index.songs = ["a": DownloadedSong(track: song("a"), stream: FakeMusic.stream("a"), added: .now)]
        try await add("a", to: rig)
        await rig.play(songs("a"))
        rig.player.handle(.failed(id: try #require(rig.playing).id, message: "Damaged."))
        await rig.settle()
        let url = try #require(rig.playing?.url)
        #expect(rig.player.downloads.holds(url) && !streamed("a", rig))
    }

    @Test func aFailingFileIsNotHadUntilReplaced() async throws {
        let rig = await started()
        let downloads = rig.player.downloads
        try await add("a", to: rig)
        downloads.index.collections = [DownloadedCollection(route: .album("MPRE"), title: "Album", subtitle: "", thumbnail: nil, tracks: [song("a")])]
        downloads.changed()
        await rig.play(songs("a"))
        // Both the stream and the download wait, so neither ends here
        rig.music.set { $0.held.insert("a") }
        rig.player.handle(.failed(id: try #require(rig.playing).id, message: "Damaged."))
        #expect(!rig.player.files.holds("a") && rig.player.files.has("a"), "still there to remove")
        #expect(downloads.progress["a"] != nil && downloads.state(of: .album("MPRE")) != .downloaded, "downloaded meanwhile")
        try await add("a", to: rig)
        #expect(rig.player.files.holds("a") && rig.player.files.stream(for: "a") != nil, "the new file plays")
        #expect(downloads.progress["a"] == nil && downloads.state(of: .album("MPRE")) == .downloaded)
        rig.music.release("a")
    }

    @Test func aFileThatWontCopyIsPassedOver() async throws {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        let tags = FLACTags(title: "Gone", artist: "Artist", album: nil, seconds: 200, bytes: 4, gain: -8)
        let gone = PickedFLAC(url: FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flac"), tags: tags, song: song("a"))
        await rig.player.files.add([gone])
        #expect(await toasts.next() == "Added 0 of 1 songs")
        try await add("b", to: rig)
        #expect(await toasts.next() == "Added 1 songs" && rig.player.files.holds("b") && !rig.player.files.holds("a"))
    }

    @Test func aFileAddedWhileItsSongDownloadsStopsTheDownload() async throws {
        let rig = await started()
        rig.music.set { $0.held.insert("a") }
        rig.player.downloads.download(song("a"))
        #expect(rig.player.downloads.progress["a"] != nil)
        try await add("a", to: rig)
        #expect(rig.player.downloads.progress["a"] == nil)
        rig.music.release("a")
        await rig.yieldToTasks()
        #expect(rig.player.downloads.songCount == 0)
    }

    @Test func aDownloadHeldAsAFileListsAsHad() async throws {
        let rig = await started()
        let downloads = rig.player.downloads
        downloads.follow(online: false, metered: false)
        downloads.download(song("a"))
        try await add("a", to: rig)
        #expect(downloads.page?.headerTracks.map(\.id) == ["a"] && downloads.canRemove("a"))
        downloads.remove(song("a"))
        #expect(downloads.isEmpty && downloads.page == nil && rig.player.files.holds("a"))
    }

    @Test func aListLockedAtLaunchComesBackWithAnAddAndKeepsItsCopy() async throws {
        let (store, folder) = try store(holding: ["a"])
        let path = list(of: folder).path(percentEncoded: false)
        try JSONEncoder().encode(["a": entry("a")]).write(to: list(of: folder))
        // Unreadable as a locked file is
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        let rig = await started(Rig(store: store))
        #expect(!rig.player.files.has("a"))
        try await add("b", to: rig)
        #expect(!rig.player.files.has("b") && !folder.appending(path: "b").exists, "refused while locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        try await add("b", to: rig)
        await rig.yieldToTasks()
        #expect(rig.player.files.holds("a") && rig.player.files.holds("b"))
        #expect(folder.appending(path: "a").exists && folder.appending(path: "b").exists)
    }

    @Test func anUndecodableListIsSetAsideAndItsFilesKeptForGood() async throws {
        let (store, folder) = try store(holding: ["a"])
        store.save(["not", "a list"], to: .files)
        let rig = await started(Rig(store: store))
        try await add("b", to: rig)
        await rig.yieldToTasks()
        #expect(folder.appending(path: "a").exists && rig.player.files.holds("b"))
        let next = await started(Rig(store: store))
        await next.yieldToTasks()
        #expect(folder.appending(path: "a").exists && next.player.files.holds("b"), "the launch after the add sweeps nothing")
        next.player.files.removeAll()
        try await add("c", to: next)
        await next.yieldToTasks()
        let last = await started(Rig(store: store))
        #expect(folder.appending(path: "a").exists && !folder.appending(path: "b").exists && last.player.files.holds("c"), "nor after Remove all")
    }

    @Test func anEntryThatWontDecodeLosesOnlyItselfAndNoFileIsSwept() async throws {
        let (store, folder) = try store(holding: ["a", "b"])
        var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(["a": entry("a")])) as? [String: Any])
        saved["b"] = ["track": 3]
        try JSONSerialization.data(withJSONObject: saved).write(to: list(of: folder))
        let rig = await started(Rig(store: store))
        #expect(rig.player.files.holds("a") && !rig.player.files.has("b"))
        try await add("c", to: rig)
        let next = await started(Rig(store: store))
        await next.yieldToTasks()
        #expect(next.player.files.holds("a") && next.player.files.holds("c"))
        #expect(["a", "b", "c"].allSatisfy { folder.appending(path: $0).exists })
    }

    @Test func anEntryWithFieldsSinceDroppedStillReads() throws {
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry("a"))) as? [String: Any])
        old["sampleRate"] = 44_100
        old["bits"] = 16
        old["channels"] = 2
        let read = try JSONDecoder().decode(YourFile.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(read.track.id == "a" && read.bytes == 4)
    }

    @Test func aSongWithAFileIsNeverDownloadedWhileItIs() async throws {
        let rig = await started()
        let downloads = rig.player.downloads
        try await add("a", to: rig)
        downloads.index.collections = [DownloadedCollection(route: .album("MPRE"), title: "Album", subtitle: "", thumbnail: nil, tracks: [song("a")])]
        downloads.changed()
        #expect(downloads.progress["a"] == nil && downloads.state(of: "a") == .downloaded && downloads.state(of: .album("MPRE")) == .downloaded)
        #expect(downloads.page(for: .album("MPRE"))?.headerTracks.map(\.id) == ["a"], "it plays offline")
        #expect(downloads.songCount == 0, "nor counts as downloaded")
        rig.player.files.remove("a")
        #expect(downloads.progress["a"] != nil, "fetched once the file goes")
    }

    @Test func theSameFileIsKnownByItsLength() async throws {
        let rig = await started()
        try await add("a", to: rig)
        #expect(rig.player.files.holds(bytes: 4, seconds: 200) && !rig.player.files.holds(bytes: 5, seconds: 200))
    }

    @Test func entriesWhoseFileIsGoneAreDroppedAndStrayFilesSwept() async throws {
        let (store, folder) = try store(holding: ["a", "stray"])
        store.save(["a": entry("a"), "b": entry("b")], to: .files)
        let rig = await started(Rig(store: store))
        #expect(rig.player.files.holds("a") && !rig.player.files.holds("b"))
        #expect(!folder.appending(path: "stray").exists && folder.appending(path: "a").exists, "swept before the launch goes on")
    }

    @Test func replayGainBecomesYouTubesLoudness() {
        // A song at YouTube's reference, about -14 LUFS, has a ReplayGain of -4 dB
        #expect(YourFiles.loudness(replayGain: -4) == 0)
        #expect(YourFiles.loudness(replayGain: -8) == 4)
        #expect(YourFiles.loudness(replayGain: 2) == -6, "a quiet file turned up")
    }
}
