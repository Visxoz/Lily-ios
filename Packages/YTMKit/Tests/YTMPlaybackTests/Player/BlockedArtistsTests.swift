import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

/// Each `song(id)` has its own artist ID, `UC<id>`, though all are named "Artist", so blocks here have names of their own.
@MainActor
struct BlockedArtistsTests {
    private func block(_ ids: String..., in rig: Rig) {
        rig.settings.value.blockedArtists = ids.map { ArtistRef(id: "UC\($0)", name: "Artist \($0)") }
        rig.player.apply(rig.settings.value)
    }

    @Test func playLeavesOutBlockedArtistsButTheSongChosen() async {
        let rig = await started()
        block("b", "c", in: rig)
        rig.player.play(songs("a", "b", "c", "d"), startAt: 1)
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "d"])
        #expect(rig.player.current?.id == "b")
    }

    @Test func saysSoWhenEverySongIsBlocked() async {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        block("a", in: rig)
        rig.player.play(songs("a"))
        #expect(rig.player.current == nil)
        #expect(await toasts.next() == "Every song here is blocked or filtered out")
    }

    @Test func playLeavesOutListedArtistsButTheSongChosen() async {
        let rig = await started()
        rig.settings.listed = ListedArtists(["ARTIST"])
        rig.player.play(songs("a", "b"), startAt: 0)
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["a"])
        #expect(rig.player.current?.id == "a")
    }

    @Test func aLongPlaylistWhoseFirstPageIsAllBlockedStartsOnABatchThatPlays() async {
        let rig = await started()
        rig.music.set { $0.playlistBatches["PL"] = [songs("a"), songs("b"), songs("c")] }
        block("a", in: rig)
        let given = ObservedChange()
        await rig.player.play(Card(kind: .playlist, id: "PL", title: "List"), whole: { _ in given.mark() })
        #expect(rig.player.current?.id == "b")
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["b", "c"])
        #expect(given.happened, "the whole list is kept")
    }

    @Test func aPlaylistWhoseRestAllCameInWhileWaitingIsKeptWhole() async {
        let rig = await started()
        rig.music.set { $0.playlistBatches["PL"] = [songs("a"), songs("b")] }
        block("a", in: rig)
        let given = ObservedChange()
        await rig.player.play(Card(kind: .playlist, id: "PL", title: "List"), whole: { _ in given.mark() })
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["b"])
        #expect(given.happened)
    }

    @Test func aLongPlaylistAllBlockedSaysSoOnceItIsAllIn() async {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        rig.music.set { $0.playlistBatches["PL"] = [songs("a"), songs("a")] }
        block("a", in: rig)
        await rig.player.play(Card(kind: .playlist, id: "PL", title: "List"))
        #expect(rig.player.current == nil)
        #expect(await toasts.next() == "Every song here is blocked or filtered out")
    }

    @Test func aLongPlaylistAllBlockedSaysSoOnlyOnceTheRestFailsToLoad() async {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        rig.music.set {
            $0.playlistBatches["PL"] = [songs("a"), songs("c")]
            $0.failingBatches = ["PL#1"]
        }
        rig.player.play(songs("x"))
        await rig.settle()
        block("a", in: rig)
        let page = Page(
            header: PageHeader(title: "List", playlistId: "PL"),
            sections: [.tracks(TrackSection(title: "", tracks: songs("a"), mode: .section))],
            more: .tracks(token: "PL#1")
        )
        await rig.player.play(page)
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["x"], "the queue playing is left alone")
        #expect(await toasts.next() == "Couldn't load the rest of this playlist")
    }

    @Test func blockingTheSongARadioWasStartedFromPlaysOnIntoItWithoutItWhenItLands() async {
        let rig = await started()
        rig.music.set {
            $0.radios["a"] = songs("x", "y")
            $0.held = ["radio a"]
        }
        rig.player.startRadio(from: song("a"))
        await rig.soundStartsUnsettled()
        block("a", in: rig)
        await rig.yieldToTasks()
        #expect(!rig.player.isPlaying && rig.player.current?.id == "a", "stopped while the radio loads")
        rig.music.release("radio a")
        await rig.settle()
        #expect(rig.player.current?.id == "x")
        #expect(rig.player.queue.items.map(\.id) == ["x", "y"], "its entry goes once skipped past")
    }

    @Test func unblockingAnotherLeavesASongChosenPlaying() async {
        let rig = await started()
        block("a", "c", in: rig)
        await rig.play(songs("a", "b"), startAt: 0)
        block("a", in: rig)
        await rig.settle()
        #expect(rig.player.current?.id == "a" && rig.player.isPlaying)
    }

    @Test func autoplayLeavesOutBlockedArtists() async {
        let rig = await started()
        block("b", in: rig)
        rig.music.set { $0.radios["a"] = songs("a", "b", "c") }
        await rig.play(songs("a"))
        await rig.tick(at: 100)
        #expect(rig.player.queue.items.map(\.id) == ["a", "c"])
    }

    @Test func blockingTakesTheArtistOutOfTheQueueAndSkipsTheSongPlaying() async {
        let rig = await started().play(songs("a", "b", "c"))
        block("a", "c", in: rig)
        await rig.settle()
        #expect(rig.player.current?.id == "b")
        #expect(rig.player.queue.items.map(\.id) == ["b"], "the song skipped too, so a repeat never comes back to it")
    }

    @Test func blockingASongTakesItOutOfTheQueueAndSkipsItButStillPlaysItChosen() async {
        let rig = await started().play(songs("a", "b", "c", "d"))
        for id in ["a", "c"] { _ = rig.settings.value.toggleBlock(song: song(id)) }
        rig.player.apply(rig.settings.value)
        await rig.settle()
        #expect(rig.player.current?.id == "b")
        #expect(rig.player.queue.items.map(\.id) == ["b", "d"])
        rig.player.play(songs("a", "b", "c"), startAt: 0)
        await rig.settle()
        #expect(rig.player.current?.id == "a", "chosen")
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"])
    }

    @Test func blockingLeavesASongPausedWhereItIs() async {
        let rig = await started().play(songs("a", "b"))
        rig.player.setPaused(true)
        block("a", in: rig)
        await rig.settle()
        #expect(rig.player.current?.id == "a" && !rig.player.isPlaying, "skipping would start playback")
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"])
    }

    @Test func blockingALoneSongOnRepeatStopsRatherThanRestartingIt() async {
        let rig = await started()
        rig.settings.value.repeatMode = .all
        rig.player.apply(rig.settings.value)
        await rig.play(songs("a"))
        await rig.tick(at: 100)
        let played = rig.audio.played.count
        block("a", in: rig)
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.player.current?.id == "a")
        #expect(rig.audio.played.count == played, "not restarted")
    }

    @Test func blockingTheLastSongStopsRatherThanAutoplayingItsRadio() async {
        let rig = await started()
        // Its radio, queued as it started, brings nothing new.
        rig.music.set { $0.radios["a"] = songs("a") }
        await rig.play(songs("a"))
        await rig.tick(at: 100)
        let played = rig.audio.played.count
        block("a", in: rig)
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.player.current?.id == "a", "stopped on it")
        #expect(rig.audio.played.count == played, "not restarted")
        #expect(rig.music.calls.filter { $0 == "radio a" }.count == 1, "no radio of it asked for")
    }

    @Test func blockingTheLastSongDropsTheRadioAutoplayQueuedFromIt() async {
        let rig = await started()
        rig.music.set { $0.radios["a"] = songs("x", "y") }
        await rig.play(songs("a"))
        await rig.tick(at: 100)
        #expect(rig.player.queue.items.map(\.id) == ["a", "x", "y"])
        block("a", in: rig)
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.player.current?.id == "a", "stopped on it")
        #expect(rig.player.queue.items.map(\.id) == ["a"])
    }

    @Test func blockingTheLastSongPausedDropsItsRadioToo() async {
        let rig = await started()
        rig.music.set { $0.radios["a"] = songs("x", "y") }
        await rig.play(songs("a"))
        rig.player.setPaused(true)
        block("a", in: rig)
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.player.current?.id == "a", "left where it is")
        #expect(rig.player.queue.items.map(\.id) == ["a"])
    }

    /// Fresh in the rig's store, so the list never loads from the network
    private func keepAIList(in rig: Rig) throws {
        let file = rig.store.aiArtists
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(("artist,id\n" + (0..<AIArtists.minNames).map { "Artist \($0),\($0)\n" }.joined()).utf8).write(to: file)
    }

    /// By an artist on the kept list, which no `song(id)` is
    private func aiSong(_ id: String) -> Track {
        var track = song(id)
        track.artists = [ArtistRef(id: nil, name: "Artist 0")]
        return track
    }

    @Test func turningBlockAIOnTakesTheListsSongsOutButTheOnePlaying() async throws {
        let rig = await started()
        try keepAIList(in: rig)
        await rig.play([aiSong("a"), song("b"), aiSong("c"), song("d")])
        rig.settings.value.blockAI = true
        rig.player.apply(rig.settings.value)
        await rig.player.aiArtistsLoad?.value
        await rig.settle()
        #expect(rig.settings.listed?.count == AIArtists.minNames)
        #expect(rig.player.current?.id == "a" && rig.player.isPlaying, "not skipped")
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "d"])
    }

    @Test func turningBlockAIOnAsksYouTubeAboutTheSongComingUpButNotTheOnePlaying() async throws {
        let rig = await started()
        try keepAIList(in: rig)
        rig.music.set { $0.aiTagged = ["b", "c"] }
        await rig.play(songs("a", "b", "c"))
        rig.player.next()
        await rig.settle()
        rig.settings.value.blockAI = true
        rig.player.apply(rig.settings.value)
        await rig.player.aiArtistsLoad?.value
        while let lookup = rig.player.aiTagLookups.values.first { await lookup.task.value }
        await rig.settle()
        #expect(rig.player.current?.id == "b" && rig.player.isPlaying, "not skipped")
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"])
        #expect(rig.music.calls.filter { $0.hasPrefix("aiTag ") } == ["aiTag c"])
    }

    @Test func turningBlockAIOnInLowDataModeAsksNothingAboutTheSongComingUp() async throws {
        let rig = await started()
        try keepAIList(in: rig)
        rig.music.set { $0.aiTagged = ["b"] }
        await rig.play(songs("a", "b"))
        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        rig.settings.value.blockAI = true
        rig.player.apply(rig.settings.value)
        await rig.player.aiArtistsLoad?.value
        await rig.settle()
        #expect(rig.player.aiTagLookups.isEmpty)
        #expect(!rig.music.calls.contains { $0.hasPrefix("aiTag ") })
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"])
    }

    @Test func anAnswerAskedForBeforeBlockAIWentOffAndOnAgainChangesNothing() async throws {
        let rig = await started()
        try keepAIList(in: rig)
        rig.music.set {
            $0.aiTagged = ["b"]
            $0.held = ["aiTag b"]
        }
        await rig.play(songs("a", "b"))
        rig.settings.value.blockAI = true
        rig.player.apply(rig.settings.value)
        let stale = try #require(rig.player.aiTagLookups["b"]?.task)
        rig.settings.value.blockAI = false
        rig.player.apply(rig.settings.value)
        // Low Data Mode, so going on again asks nothing afresh
        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        rig.settings.value.blockAI = true
        rig.player.apply(rig.settings.value)
        await rig.player.aiArtistsLoad?.value
        rig.music.release("aiTag b")
        await stale.value
        await rig.settle()
        #expect(rig.player.aiTagLookups.isEmpty)
        #expect(!rig.settings.isAITagged(song("b")))
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"])
    }

    @Test func turningBlockAIOnJudgesTheVersionPickedForTheSongComingUp() async throws {
        let rig = await started()
        try keepAIList(in: rig)
        rig.music.set { $0.aiTagged = ["o"] }
        rig.player.pickVersion(song("v", video: true), for: song("o"))
        // Before first sound, so nothing has swapped the pick in yet
        rig.player.play(songs("a", "o"), startAt: 0)
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["a", "o"])
        rig.settings.value.blockAI = true
        rig.player.apply(rig.settings.value)
        await rig.player.aiArtistsLoad?.value
        while let lookup = rig.player.aiTagLookups.values.first { await lookup.task.value }
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["a", "v"])
        #expect(!rig.music.calls.contains("aiTag o"))
    }

    @Test func aListThatFailedAsBlockAIWentOnTakesItsSongsOutOnceItLoads() async throws {
        let rig = await started().play([aiSong("a"), song("b"), aiSong("c"), song("d")])
        // On without a load, as after one failed with no copy kept
        rig.player.applied?.blockAI = true
        rig.settings.value.blockAI = true
        rig.player.aiArtistsPurgeOwed = true
        try keepAIList(in: rig)
        rig.player.aiArtistsDue = .now
        rig.player.refreshAIArtistsIfDue()
        await rig.player.aiArtistsLoad?.value
        await rig.settle()
        #expect(rig.settings.listed?.count == AIArtists.minNames)
        #expect(!rig.player.aiArtistsPurgeOwed)
        #expect(rig.player.current?.id == "a" && rig.player.isPlaying, "not skipped")
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "d"])
    }

    @Test func launchAndDueLoadsLeaveTheQueueAsItIs() async throws {
        let rig = Rig()
        try keepAIList(in: rig)
        var queue = Queue<Track>(seed: 1)
        queue.set(items: [aiSong("a"), song("b"), aiSong("c")], start: 0, shuffle: false)
        try rig.store.save(#require(SessionSnapshot(queue, position: 0, duration: 200)), to: .session)
        rig.settings.value.blockAI = true
        await rig.player.start()
        #expect(!rig.player.aiArtistsPurgeOwed)
        await rig.player.aiArtistsLoad?.value
        // The launch load may beat the session restore, this one comes after
        rig.player.aiArtistsDue = .now
        rig.player.refreshAIArtistsIfDue()
        await rig.player.aiArtistsLoad?.value
        await rig.settle()
        #expect(rig.settings.listed?.count == AIArtists.minNames)
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "c"])
    }

    @Test func turningBlockAIOffForgetsTheList() async throws {
        let rig = Rig()
        try keepAIList(in: rig)
        // Off, as skipping disliked songs, on by default, is a block of its own
        rig.settings.value.skipDisliked = false
        rig.settings.value.blockAI = true
        await rig.player.start()
        await rig.player.aiArtistsLoad?.value
        #expect(rig.settings.listed?.count == AIArtists.minNames)
        rig.settings.value.blockAI = false
        rig.player.apply(rig.settings.value)
        await rig.settle()
        #expect(rig.settings.listed == nil)
        #expect(rig.settings.blocked.isEmpty)
    }

    @Test func aFailedAIListIsAskedForAgainLaterEachTimeUpToADay() {
        let minutes = (0..<9).map { PlayerController.aiArtistsRetry(after: $0) / .seconds(60) }
        #expect(minutes == [15, 30, 60, 120, 240, 480, 960, 1440, 1440])
    }

    @Test func aSparedArtistOutlastsTheListUntilUnspared() async throws {
        let rig = await started()
        try keepAIList(in: rig)
        rig.settings.value.sparedArtists = [ArtistRef(id: nil, name: "artist 0")]
        await rig.play([aiSong("a"), song("b"), aiSong("c"), song("d")])
        rig.settings.value.blockAI = true
        rig.player.apply(rig.settings.value)
        await rig.player.aiArtistsLoad?.value
        await rig.settle()
        #expect(rig.settings.isAIListed(ArtistRef(id: nil, name: "Artist 0")))
        #expect(!rig.settings.blocked.has(aiSong("x")), "plays in queues, radios and smart downloads")
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "c", "d"], "the purge leaves it")
        rig.settings.value.sparedArtists = []
        rig.player.apply(rig.settings.value)
        await rig.settle()
        #expect(rig.player.current?.id == "a" && rig.player.isPlaying, "not skipped, as the list skips none")
        #expect(rig.player.queue.items.map(\.id) == ["a", "b", "d"])
        #expect(rig.settings.blocked.has(aiSong("x")))
    }

    @Test func sparingKeepsAnArtistBlockedByHandBlocked() {
        let artist = ArtistRef(id: nil, name: "Artist 0")
        let blocked = Blocked(artists: [artist], listed: ListedArtists(["Artist 0"]), spared: [artist])
        #expect(blocked.has(aiSong("a")))
        #expect(!Blocked(listed: ListedArtists(["Artist 0"]), spared: [artist]).has(aiSong("a")))
        var byTwo = aiSong("b")
        byTwo.artists.append(ArtistRef(id: nil, name: "Artist 1"))
        #expect(Blocked(listed: ListedArtists(["Artist 0", "Artist 1"]), spared: [artist]).has(byTwo), "another listed artist still blocks")
    }
}
