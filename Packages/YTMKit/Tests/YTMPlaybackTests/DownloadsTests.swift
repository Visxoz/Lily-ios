import Foundation
import Observation
import Testing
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

    @Test func aCollectionWithASongYouTubeWontSendStillFinishes() {
        let downloads = Rig().player.downloads
        let (a, b) = (song("a"), song("b"))
        downloads.index.collections = [DownloadedCollection(route: .album("MPRE"), title: "Album", subtitle: "", thumbnail: nil, tracks: [a, b])]
        downloads.index.songs = ["a": downloaded(a)]
        downloads.failed = ["b"]
        #expect(downloads.state(of: .album("MPRE")) == .downloaded)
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
        downloads.failed = ["b"]
        #expect(downloads.page?.sections.count == 1, "a failed song isn't shown as on its way")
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
        downloads.failed = ["a"]
        downloads.download(song("a"))
        #expect(downloads.index.singles.map(\.id) == ["a"])
        #expect(downloads.failed.isEmpty)
    }

    @Test func manyPickedSongsDownloadInOneGo() async {
        let rig = Rig()
        let downloads = rig.player.downloads
        downloads.index.singles = [song("b"), song("d")]
        downloads.failed = ["b"]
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
}
