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

    @Test func anArtistOpensOnTheirDownloadsOffline() throws {
        let downloads = Rig().player.downloads
        // Two artists of one name, told apart by ID, one a guest on the other's album
        let (mine, coming, other) = (song("a"), song("b"), song("c"))
        var guest = song("d")
        guest.artists.append(ArtistRef(id: "UCa", name: "Artist"))
        downloads.index.singles = [mine]
        downloads.index.collections = [
            DownloadedCollection(route: .album("MPRE1"), title: "Guest", subtitle: "", thumbnail: nil, tracks: [other, guest]),
            DownloadedCollection(route: .album("MPRE2"), title: "On its way", subtitle: "", thumbnail: nil, tracks: [coming]),
            DownloadedCollection(route: .playlist("PL"), title: "List", subtitle: "", thumbnail: nil, tracks: [mine]),
        ]
        downloads.index.songs = ["a": downloaded(mine), "c": downloaded(other), "d": downloaded(guest)]
        #expect(downloads.page(for: .artist("UCa")) == nil, "not known to be offline")
        downloads.follow(online: false, metered: false)

        let page = try #require(downloads.page(for: .artist("UCa")))
        #expect(page.header?.title == "Artist")
        #expect(Set(page.headerTracks.map(\.id)) == ["a", "d"])
        #expect(page.sections.map(\.title) == ["Songs", "Albums"])
        guard case .cards(let albums)? = page.sections.last else {
            Issue.record("no albums section")
            return
        }
        #expect(albums.cards.map(\.id) == ["MPRE1"], "no playlists")
        #expect(downloads.page(for: .artist("UCb")) == nil, "nothing on the phone yet")

        downloads.follow(online: true, metered: false)
        #expect(downloads.page(for: .artist("UCa")) == nil, "online a failed load says so")
        #expect(downloads.page(for: .album("MPRE1")) != nil, "albums show either way")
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
}
