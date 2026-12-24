import AudioToolbox
import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct YourFilesTests {
    /// A file of four bytes unless given contents, read here only for its lyrics
    private func add(
        _ id: String, to rig: Rig, gain: Double? = -8, song track: YTMCore.Track? = nil, format: AudioFormatID = kAudioFormatFLAC,
        contents: Data = Data("fLaC".utf8)
    ) async throws {
        let source = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flac")
        try contents.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let tags = FileTags(title: "Song \(id)", artist: "Artist", album: nil, seconds: 200, bytes: 4, gain: gain, format: format)
        await rig.player.files.add([PickedAudio(url: source, tags: tags, song: track ?? song(id))])
    }

    /// STREAMINFO of 44.1 kHz mono 16 bit, then a comment of `lyrics`
    private func flac(lyrics: String) -> Data {
        let le = { (value: Int) in (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let comment = Array("LYRICS=\(lyrics)".utf8)
        let comments = le(0) + le(1) + le(comment.count) + comment
        let info: [UInt8] = [0, 0, 0, 34, 0x10, 0, 0x10, 0, 0, 0, 0, 0, 0, 0, 0x0A, 0xC4, 0x40, 0xF0, 0, 0, 0, 0] + [UInt8](repeating: 0, count: 16)
        let last: [UInt8] = [0x84, 0, 0, UInt8(comments.count)]
        return Data(Array("fLaC".utf8) + info + last + comments)
    }

    /// Its artwork on a host off the allowlist, so never fetched, and the file has no picture
    private func pictured(_ id: String) -> YTMCore.Track {
        var track = song(id)
        track.thumbnail = "https://example.com/\(id).jpg"
        return track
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

    @Test func aSongLinkPlaysYourFileWithoutItsRadio() async throws {
        let rig = await started()
        try await add("a", to: rig)
        await rig.player.play(songId: "a", at: 30)
        await rig.settle()
        #expect(rig.player.current?.id == "a" && rig.player.currentTime == 30)
    }

    @Test(arguments: [(kAudioFormatMPEG4AAC, YTMCore.AudioCodec.aac, "AAC"), (kAudioFormatAppleLossless, .alac, "ALAC")])
    func anM4AFileBadgesAsItsCodecAndIsNeverKeptInTheSession(format: AudioFormatID, codec: YTMCore.AudioCodec, badge: String) async throws {
        let rig = await started()
        try await add("a", to: rig, format: format)
        rig.player.play(songs("a"))
        await rig.settle()
        #expect(rig.player.stream?.codec == codec && rig.player.stream?.badge.hasPrefix(badge) == true)
        rig.player.persistSession()
        let session = try #require(rig.store.load(SessionSnapshot.self, from: .session))
        #expect(session.queue.map(\.id) == ["a"] && session.stream == nil, "its list gives it again")
    }

    @Test func anEntryFromBeforeCodecsPlaysAsFLAC() async throws {
        let (store, folder) = try store(holding: ["a"])
        try JSONEncoder().encode(["a": entry("a")]).write(to: list(of: folder))
        let rig = await started(Rig(store: store))
        rig.player.play(songs("a"))
        await rig.settle()
        #expect(rig.player.stream?.itag == 0 && rig.player.stream?.codec == .flac)
    }

    @Test func aVideoNextPlaysTheFileOfItsSongVersionAndNoOther() async throws {
        let rig = await started()
        rig.music.set {
            $0.songVersions["v"] = song("s")
            $0.songVersions["w"] = song("t")
        }
        try await add("s", to: rig)
        await rig.play([song("a"), song("v", video: true), song("w", video: true)])
        rig.player.next()
        await rig.soundStarts()
        let item = try #require(rig.playing)
        #expect(rig.player.current?.id == "s" && rig.player.files.holds(item.url))
        rig.player.next()
        await rig.settle()
        #expect(rig.playing?.url.isFileURL == false, "another song's version streams")
    }

    @Test func withoutReplayGainYouTubesLoudnessIsAskedOnce() async throws {
        let rig = await started()
        try await add("a", to: rig, gain: nil)
        #expect(rig.music.calls.filter { $0 == "loudness a" }.count == 1, "uses minimal loudness endpoint")
        #expect(!rig.music.calls.contains("stream a"), "never fetches full stream formats for loudness")
        #expect(rig.player.files.stream(for: "a")?.loudnessDb == FakeMusic.stream("a").loudnessDb)
    }

    @Test func eachFileIsSavedBeforeItsLoudnessIsAsked() async throws {
        let rig = await started()
        rig.music.set { $0.held.insert("a") }
        let adding = Task { try await add("a", to: rig, gain: nil) }
        for _ in 0..<5000 {
            guard !rig.music.calls.contains("loudness a") else { break }
            try await Task.sleep(for: .milliseconds(1))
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
        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged))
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
        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged))
        await rig.settle()
        let url = try #require(rig.playing?.url)
        #expect(rig.player.downloads.holds(url) && !streamed("a", rig))
        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged))
        await rig.settle()
        #expect(rig.audio.removedCopies.isEmpty, "a download is never a copy in the play cache")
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
        rig.player.handle(.failed(id: try #require(rig.playing).id, failure: .damaged))
        #expect(!rig.player.files.holds("a") && rig.player.files.has("a"), "still there to remove")
        #expect(downloads.progress["a"] != nil && downloads.state(of: .album("MPRE")) != .downloaded, "downloaded meanwhile")
        try await add("a", to: rig)
        #expect(rig.player.files.holds("a") && rig.player.files.stream(for: "a") != nil, "the new file plays")
        #expect(downloads.progress["a"] == nil && downloads.state(of: .album("MPRE")) == .downloaded)
        rig.music.release("a")
    }

    @Test func aRemovalAsItsSongIsAddedAgainNeverDeletesTheNewCopy() async throws {
        let rig = await started()
        let copy = rig.store.files.appending(path: "Audio/a")
        try await add("a", to: rig)
        rig.player.files.remove("a")
        try await add("a", to: rig)
        await rig.yieldToTasks()
        #expect(rig.player.files.holds("a") && copy.exists, "removed before the copy")
        let again = Task { try await add("a", to: rig) }
        await Task.yield()
        rig.player.files.remove("a")
        try await again.value
        await rig.yieldToTasks()
        // Under load the add may end before the removal, which then takes both
        #expect(rig.player.files.holds("a") == copy.exists, "removed as it copies, never an entry without its copy")
    }

    @Test func aFileThatWontCopyIsPassedOver() async throws {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        let tags = FileTags(title: "Gone", artist: "Artist", album: nil, seconds: 200, bytes: 4, gain: -8, format: kAudioFormatFLAC)
        let gone = PickedAudio(url: FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flac"), tags: tags, song: song("a"))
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
        #expect(rig.player.downloads.index.songs.isEmpty)
    }

    @Test func aDownloadHeldAsAFileListsAsHad() async throws {
        let rig = await started()
        let downloads = rig.player.downloads
        downloads.follow(online: false, metered: false)
        downloads.download(song("a"))
        try await add("a", to: rig)
        #expect(downloads.page?.headerTracks.map(\.id) == ["a"] && downloads.canRemove("a"))
        let meta = "\(Formatting.songs(1)) • \(Int64(4).formatted(.byteCount(style: .file)))"
        #expect(downloads.songCount == 1 && downloads.bytes == 4 && downloads.page?.header?.meta == meta, "counted as listed")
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

    @Test func aListAnOlderBuildSetAsideKeepsItsFilesTillTheUserNextSaves() async throws {
        let (store, folder) = try store(holding: ["a"])
        store.save(["not", "a list"], to: .files)
        store.setAside(.files)
        _ = await started(Rig(store: store))
        let rig = await started(Rig(store: store))
        await rig.yieldToTasks()
        #expect(folder.appending(path: "a").exists && store.isSetAside(.files), "kept through launches without an add or remove")
        try await add("b", to: rig)
        await rig.yieldToTasks()
        #expect(rig.player.files.holds("b") && !store.isSetAside(.files), "dropped once the add is written")
        let next = await started(Rig(store: store))
        await next.yieldToTasks()
        #expect(!folder.appending(path: "a").exists && folder.appending(path: "b").exists && next.player.files.holds("b"))
    }

    @Test func anEntryThatWontDecodeLosesOnlyItselfItsFileKeptTillTheUserNextSaves() async throws {
        let (store, folder) = try store(holding: ["a", "b"])
        var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(["a": entry("a")])) as? [String: Any])
        saved["b"] = ["track": 3]
        try JSONSerialization.data(withJSONObject: saved).write(to: list(of: folder))
        let lyrics = store.downloads.appending(path: "Lyrics/b")
        try FileManager.default.createDirectory(at: lyrics.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: lyrics)
        let rig = await started(Rig(store: store))
        #expect(rig.player.files.holds("a") && !rig.player.files.has("b"))
        #expect(lyrics.exists && folder.appending(path: "b").exists, "kept with the lost entry's file")
        let again = await started(Rig(store: store))
        await again.yieldToTasks()
        #expect(again.player.files.holds("a") && folder.appending(path: "b").exists && lyrics.exists, "kept through launches without an add or remove")
        try await add("c", to: again)
        let next = await started(Rig(store: store))
        await next.yieldToTasks()
        #expect(next.player.files.holds("a") && next.player.files.holds("c"))
        #expect(["a", "c"].allSatisfy { folder.appending(path: $0).exists } && !folder.appending(path: "b").exists && !lyrics.exists)
    }

    @Test func aListThatWontReadWholeIsLeftByteForByteTillTheUserSaves() async throws {
        let (store, folder) = try store(holding: ["a", "b"])
        var lost = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(["a": entry("a")])) as? [String: Any])
        lost["b"] = ["track": 3]
        for written in [try JSONSerialization.data(withJSONObject: lost), Data(#"["not", "a list"]"#.utf8)] {
            try written.write(to: list(of: folder))
            let rig = await started(Rig(store: store))
            await rig.yieldToTasks()
            // Nothing read, so nothing to remove
            if rig.player.files.page == nil { rig.player.files.removeAll() }
            // Waits for any queued write
            #expect(store.exists(.files) && !store.isSetAside(.files))
            #expect(try Data(contentsOf: list(of: folder)) == written, "as a newer version wrote it")
            #expect(["a", "b"].allSatisfy { folder.appending(path: $0).exists })
        }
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
        #expect(downloads.index.songs.isEmpty, "nor is downloaded")
        rig.player.files.remove("a")
        #expect(downloads.progress["a"] != nil, "fetched once the file goes")
    }

    @Test func aFilesLyricsAndArtworkAreKeptTillNoDownloadNorFileNeedsThem() async throws {
        let rig = await started()
        let lyrics = Lyrics(lines: ["la"])
        rig.music.set { $0.lyrics["a"] = lyrics }
        let (a, b) = (pictured("a"), pictured("b"))
        try await add("a", to: rig, song: a)
        try await add("b", to: rig, song: b)
        rig.player.downloads.setOnScreen(true)
        rig.player.downloads.resume()
        while let pass = rig.player.downloads.lyrics.loading { await pass.value }
        let fetched = await rig.player.downloads.lyrics.read("a")
        #expect(fetched == .some(lyrics) && rig.player.downloads.lyrics.saved == ["a", "b"])

        // Nothing is swept beside an index that won't decode, whose songs may be on the phone
        let stray = rig.store.downloads.appending(path: "Lyrics/stray")
        try Data().write(to: stray)
        rig.store.save(["not", "an index"], to: .downloads)
        let unread = await started(Rig(store: rig.store))
        unread.player.downloads.letGo(["stray"])
        #expect(unread.player.downloads.lyrics.saved == ["a", "b", "stray"])

        // A phone with files alone has no downloads index, yet reads them offline and sweeps the rest
        try FileManager.default.removeItem(at: rig.store.downloads.deletingLastPathComponent().appending(path: "downloads.json.unreadable"))
        let next = await started(Rig(store: rig.store))
        let downloads = next.player.downloads
        downloads.follow(online: false, metered: false)
        let kept = await downloads.lyrics.read("a")
        #expect(kept == .some(lyrics) && downloads.lyrics.saved == ["a", "b"] && !stray.exists)
        #expect(downloads.keptArtwork == ["https://example.com/a.jpg", "https://example.com/b.jpg"])

        downloads.index.singles = [a]
        downloads.index.songs = ["a": DownloadedSong(track: a, stream: FakeMusic.stream("a"), added: .now)]
        next.player.files.remove("a")
        next.player.files.remove("b")
        #expect(downloads.lyrics.saved == ["a"] && downloads.keptArtwork == ["https://example.com/a.jpg"], "a's download still needs them")
        downloads.remove(a)
        #expect(downloads.lyrics.saved.isEmpty && downloads.keptArtwork.isEmpty)
    }

    @Test func jamGuestSkipsPersonalAudioDurationAndLyricTags() async throws {
        let rig = await started()
        let id = "abcdefghijk"
        var track = song(id)
        track.duration = nil
        try await add(id, to: rig, contents: flac(lyrics: "[00:01.00]Private"))
        #expect(rig.player.withKnownDuration(track).duration == 200)
        #expect(rig.player.localStream(id) != nil)
        let tagged = try await rig.player.lyricsFetch(for: track).fetch()
        #expect(tagged.lyrics?.source == Lyrics.fromFile)
        rig.player.remember(tagged.lyrics, for: id, picked: LyricsPick(), cacheToDisk: false)

        let session = FakeJam()
        rig.player.connectJam(session, hosting: nil)
        session.emit(.connected)
        await rig.settle()
        #expect(rig.player.withKnownDuration(track).duration == nil)
        #expect(rig.player.localStream(id) == nil)
        rig.player.current = track
        rig.player.loadLyrics()
        await rig.player.lyricsLoad?.value
        #expect(rig.player.lyrics == .unavailable)
        #expect(rig.player.lyricsCache.peek(id)?.lyrics == tagged.lyrics)
        rig.player.leaveJam()
        let restored = try await rig.player.lyricsFetch(for: track).fetch()
        #expect(restored.lyrics?.source == Lyrics.fromFile)
    }

    @Test func aFilesTaggedLyricsStandUnlessASiteHasTimedOnes() async throws {
        let rig = await started()
        let timed = Lyrics(lines: ["One", "Two"], starts: [1, 2])
        rig.music.set { [timed] in $0.lyrics["a"] = timed }
        try await add("a", to: rig, contents: flac(lyrics: "One\nTwo"))
        try await add("b", to: rig, contents: flac(lyrics: "One\nTwo"))
        let fetch = { (id: String) in try await rig.player.lyricsFetch(for: song(id)).fetch() }
        let plain = Lyrics(lines: ["One", "Two"], source: Lyrics.fromFile)
        let (site, file) = try await (fetch("a"), fetch("b"))
        #expect(site.lyrics == timed && file.lyrics == plain && !site.provisional && !file.provisional)

        // YouTube failing leaves the file's, asked again later and never first again
        rig.music.set { $0.lyricsFail = true }
        let failing = try await fetch("a")
        #expect(failing.lyrics == plain && failing.provisional)
        let downloads = rig.player.downloads
        downloads.setOnScreen(true)
        for tried in 1...2 {
            downloads.resume()
            while let pass = downloads.lyrics.loading { await pass.value }
            #expect(downloads.lyrics.failed.count == tried && downloads.lyrics.halted)
        }
        #expect(downloads.lyrics.saved.isEmpty)

        // Timed tags need no site
        try await add("c", to: rig, contents: flac(lyrics: "[00:01.00]One"))
        let synced = try await fetch("c")
        #expect(synced.lyrics == Lyrics(lines: ["One"], starts: [1], source: Lyrics.fromFile) && !synced.provisional)
        #expect(!rig.music.calls.contains("lyrics c"))
    }

    @Test func aListThatWontDecodeStillLetsARemovedDownloadsLyricsGo() async throws {
        let (store, _) = try store(holding: [])
        store.save(["not", "a list"], to: .files)
        let rig = await started(Rig(store: store))
        let downloads = rig.player.downloads
        downloads.index.singles = [song("a")]
        downloads.index.songs = ["a": DownloadedSong(track: song("a"), stream: FakeMusic.stream("a"), added: .now)]
        downloads.setOnScreen(true)
        downloads.resume()
        while let pass = downloads.lyrics.loading { await pass.value }
        #expect(downloads.lyrics.saved == ["a"])
        downloads.remove(song("a"))
        #expect(downloads.lyrics.saved.isEmpty)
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

    /// Minimal FLAC with an embedded front-cover PICTURE block holding a valid JPEG
    private func flac(jpeg: Data) -> Data {
        let be = { (value: Int) in (0..<4).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let mime = Array("image/jpeg".utf8)
        let pictureBody = be(3) + be(mime.count) + mime + be(0) + [UInt8](repeating: 0, count: 16) + be(jpeg.count) + Array(jpeg)
        let info: [UInt8] = [0, 0, 0, 34, 0x10, 0, 0x10, 0, 0, 0, 0, 0, 0, 0, 0x0A, 0xC4, 0x40, 0xF0, 0, 0, 0, 0] + [UInt8](repeating: 0, count: 16)
        let size = pictureBody.count
        let header: [UInt8] = [0x86, UInt8((size >> 16) & 0xFF), UInt8((size >> 8) & 0xFF), UInt8(size & 0xFF)]
        return Data(Array("fLaC".utf8) + info + header + pictureBody)
    }

    @Test func embeddedFileArtworkIsKeptLocallyWithoutNetwork() async throws {
        let rig = await started()
        // Offline so any network artwork fetch would be disallowed
        rig.player.downloads.follow(online: false, metered: false)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(ctx.makeImage())
        let jpeg = try #require(ImagePipeline.jpeg(image))
        var track = song("a")
        let artURL = "https://lh3.googleusercontent.com/embedded-cover=w544-h544"
        track.thumbnail = artURL
        try await add("a", to: rig, song: track, contents: flac(jpeg: jpeg))
        await rig.player.files.keepArtwork()

        let canonical = "https://lh3.googleusercontent.com/embedded-cover"
        let hex = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        let saved = rig.store.downloads.appending(path: "Artwork/\(hex)")
        #expect(saved.exists, "embedded picture saved directly into offline artwork folder at 0 wire bytes")
        #expect(rig.player.files.artworkDue.isEmpty)
    }

    @Test func filesWithoutEmbeddedArtworkAreNotReparsedOnRepeatedOfflineReturns() async throws {
        let rig = await started()
        rig.player.downloads.follow(online: false, metered: false)
        try await add("a", to: rig, song: pictured("a"))
        for _ in 0..<1000 {
            guard !rig.player.files.embeddedChecked.contains("a") else { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(rig.player.files.embeddedChecked.contains("a"), "marked checked after finding no embedded picture")
        #expect(rig.player.files.artworkDue.contains("a"), "still due for network fetch once online")

        // Second offline return skips FileTags.picture because embeddedChecked already holds "a"
        await rig.player.files.keepArtwork()
        #expect(rig.player.files.artworkDue.contains("a"))

        rig.player.files.remove("a")
        #expect(!rig.player.files.embeddedChecked.contains("a") && !rig.player.files.artworkDue.contains("a"))
    }

    @Test func coldLaunchSkipsCreatingFilesFolderUntilTheUserAddsOne() async throws {
        let rig = await started()
        #expect(!rig.store.files.exists, "no Files folder created when files.json does not exist")
        try await add("a", to: rig)
        #expect(rig.store.files.exists)
        let excluded = try? rig.store.files.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        #expect(excluded == true)
    }
}
