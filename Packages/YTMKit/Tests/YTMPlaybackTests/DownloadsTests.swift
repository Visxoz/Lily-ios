import Foundation
import Observation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct DownloadsTests {
    private func downloaded(_ track: Track) -> DownloadedSong {
        DownloadedSong(track: track, stream: FakeMusic.stream(track.id), added: .now)
    }

    @Test func waitForTheLaunchToSettle() async {
        let rig = Rig()
        #expect(rig.player.downloads.held, "not competing with Home")
        await rig.player.start()
        await rig.yieldToTasks()
        #expect(!rig.player.downloads.held)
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
        var stream = FakeMusic.stream("a")
        stream.asked = StreamAsk(quality: .normal, premiumPath: false)
        rig.audio.cached["a-251"] = try JSONEncoder().encode(stream)
        let adopted = ObservedChange()
        rig.player.downloads.adoptCached = { key, length in
            if key == "a-251", length == 1000 {
                adopted.mark()
                return true
            }
            return false
        }
        rig.player.downloads.download(song("a"))
        for _ in 0..<200 where rig.player.downloads.isActive {
            try? await Task.sleep(for: .milliseconds(5))
        }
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
        downloads.collectionSynced[broken] = .now.addingTimeInterval(-Downloads.refreshEvery - 60)
        rig.music.set { $0.calls = [] }
        downloads.refreshIfDue()
        await downloads.refreshing?.value
        let syncCalls = rig.music.calls.filter { !$0.hasPrefix("stream ") }
        #expect(syncCalls == ["playlist PLbad"], "broken playlist retries alone without forcing healthy ones")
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
        await rig.yieldToTasks()
        let firstTask = try #require(downloads.lyrics.loading)

        // LDM turns on then off before firstTask unwinds -> superseded cleanly
        downloads.follow(online: true, metered: false, constrained: true)
        #expect(firstTask.isCancelled)
        downloads.follow(online: true, metered: false, constrained: false)
        let secondTask = try #require(downloads.lyrics.loading)
        #expect(secondTask != firstTask)

        rig.music.release("lyrics a")
        await firstTask.value
        await secondTask.value
        #expect(downloads.lyrics.saved == ["a"])
    }

    @Test func stoppingPartlyLoadedPlaylistDownloadHaltsPaginationAndEmitsNoErrorToast() async {
        let rig = await started()
        rig.music.set {
            $0.playlistBatches["PL"] = [songs("a"), songs("b"), songs("c")]
            $0.held = ["more PL#1"]
            $0.failingBatches = ["PL#1"]
        }
        let page = Page(
            header: PageHeader(title: "List", playlistId: "PL"),
            sections: [.tracks(TrackSection(title: "", tracks: songs("a"), mode: .section))],
            more: .tracks(token: "PL#1")
        )
        let downloading = Task { await rig.player.downloads.download(page, from: .playlist("PL")) }
        for _ in 0..<200 where !rig.music.calls.contains("more PL#1") {
            try? await Task.sleep(for: .milliseconds(5))
        }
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
        rig.player.downloads.remove(.album("MPRE1"))
        #expect(rig.player.downloads.collectionSynced.isEmpty)
    }
}
