import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

/// The songs `song(id)` makes are all by "Artist", and a queue started at a row has that song picked by hand.
@MainActor
struct AITagTests {
    /// On without loading the AI list, which only YouTube's label is wanted here
    private func blockAI(in rig: Rig) {
        rig.player.applied?.blockAI = true
        rig.settings.value.blockAI = true
    }

    /// Lets the lookups under way land, and those they set off
    private func land(_ rig: Rig) async {
        await rig.settle()
        while let lookup = rig.player.aiTagLookups.values.first {
            await lookup.task.value
            await rig.settle()
        }
    }

    private func asked(_ rig: Rig) -> [String] {
        rig.music.calls.filter { $0.hasPrefix("aiTag ") }
    }

    @Test func anAISongComingUpGoesBeforeItPlaysAndIsAskedAboutOnce() async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set { $0.aiTagged = ["b"] }
        await rig.play(songs("a", "b", "c"), startAt: 0)
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a", "c"])
        #expect(rig.settings.isAITagged(song("b")) && rig.settings.blocked.has(song("b")))
        rig.player.play(songs("x", "b"), startAt: 0)
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["x"], "kept out of queues for the session")
        #expect(asked(rig) == ["aiTag b", "aiTag c"], "not the song picked by hand, nor b again")
    }

    @Test func aSongNotAIIsAskedAboutOnceAndStays() async {
        let rig = await started()
        blockAI(in: rig)
        await rig.play(songs("a", "b"), startAt: 0)
        await land(rig)
        rig.player.next()
        await land(rig)
        #expect(rig.player.current?.id == "b")
        #expect(asked(rig) == ["aiTag b"])
    }

    @Test func aVideoIsNeverAskedAbout() async {
        let rig = await started()
        blockAI(in: rig)
        await rig.play([song("a"), song("v", video: true)], startAt: 0)
        await land(rig)
        rig.player.next()
        await land(rig)
        #expect(rig.player.current?.id == "v")
        #expect(asked(rig).isEmpty)
    }

    @Test func nothingIsAskedWithTheSwitchOff() async {
        let rig = await started()
        rig.music.set { $0.aiTagged = ["b"] }
        await rig.play(songs("a", "b"))
        rig.player.next()
        await land(rig)
        #expect(rig.player.current?.id == "b")
        #expect(asked(rig).isEmpty)
    }

    @Test func anAISongStartedUncheckedIsSkippedUnlessPickedByHand() async {
        let rig = await started()
        blockAI(in: rig)
        // Low Data Mode, so nothing is asked ahead
        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        rig.music.set { $0.aiTagged = ["b", "d"] }
        await rig.play(songs("a", "b", "c", "d"), startAt: 0)
        #expect(asked(rig).isEmpty)
        rig.player.next()
        await land(rig)
        #expect(rig.player.current?.id == "c" && rig.player.isPlaying)
        #expect(!rig.player.queue.items.map(\.id).contains("b"))
        rig.player.jump(to: rig.player.queue.items.firstIndex { $0.id == "d" } ?? 0)
        await land(rig)
        #expect(rig.player.current?.id == "d" && rig.player.isPlaying, "picked by hand")
        #expect(asked(rig) == ["aiTag b", "aiTag c"], "c as it was skipped to, never d")
    }

    @Test func aSparedArtistsSongIsNeitherAskedAboutNorLeftOut() async {
        let rig = await started()
        blockAI(in: rig)
        rig.settings.value.sparedArtists = [ArtistRef(id: nil, name: "artist")]
        rig.music.set { $0.aiTagged = ["b"] }
        await rig.play(songs("a", "b"))
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"])
        #expect(asked(rig).isEmpty)
    }

    @Test func turningTheSwitchOffForgetsWhatYouTubeSaid() async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set { $0.aiTagged = ["b"] }
        await rig.play(songs("a", "b"))
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a"])
        rig.settings.value.blockAI = false
        rig.player.apply(rig.settings.value)
        #expect(!rig.settings.isAITagged(song("b")) && !rig.settings.blocked.has(song("b")))
        rig.player.play(songs("a", "b"))
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"])
    }

    @Test func aFailedLookupIsAskedAgainLater() async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set { $0.failing = ["aiTag b"] }
        await rig.play(songs("a", "b"), startAt: 0)
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"], "taken as not AI")
        rig.music.set { $0.failing = [] }
        rig.player.next()
        await land(rig)
        #expect(asked(rig) == ["aiTag b", "aiTag b"])
    }

    @Test func aVideoWhoseSongVersionIsAIGoesWithIt() async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set {
            $0.songVersions["v"] = song("s")
            $0.aiTagged = ["s"]
        }
        await rig.play([song("a"), song("v", video: true), song("c")])
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a", "c"], "neither the song nor the video plays")
        #expect(rig.settings.blocked.has(song("v", video: true)))
        #expect(asked(rig).filter { $0 == "aiTag s" }.count == 1)
    }

    @Test func aVideoComingUpAfterItsSongWasFoundAIGoesWithoutAsking() async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set {
            $0.songVersions["v"] = song("s")
            $0.aiTagged = ["s"]
        }
        await rig.play(songs("a", "s"), startAt: 0)
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a"])
        await rig.play([song("x"), song("v", video: true)], startAt: 0)
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["x"])
        #expect(asked(rig) == ["aiTag s"])
        #expect(!rig.music.calls.contains("stream v") && !rig.music.calls.contains("segments v"), "nothing fetched for it")
    }

    @Test func aVideoPickedByHandPlaysThoughItsSongVersionIsAI() async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set { $0.aiTagged = ["s"] }
        rig.player.songVersions.found(song("s"), for: "v")
        await rig.play(songs("a", "o"), startAt: 0)
        rig.player.pickVersion(song("v", video: true), for: song("o"))
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a", "v"])
        rig.player.next()
        await land(rig)
        #expect(rig.player.current?.id == "v" && rig.player.isPlaying)
        #expect(!asked(rig).contains("aiTag s"))
    }

    @Test func aDownloadedVideoStaysThoughItsSongVersionIsAI() async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set { $0.aiTagged = ["s"] }
        rig.player.songVersions.found(song("s"), for: "v")
        rig.player.downloads.index.songs["v"] = DownloadedSong(track: song("v", video: true), stream: FakeMusic.stream("v"), added: .now)
        await rig.play([song("a"), song("v", video: true)], startAt: 0)
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a", "v"])
        #expect(!asked(rig).contains("aiTag s"))
    }

    @Test func aVideoWhoseSongVersionIsBlockedStaysThoughThatSongIsAI() async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set { $0.aiTagged = ["s"] }
        rig.player.songVersions.found(song("s"), for: "v")
        rig.settings.value.blockedSongs = [Card(kind: .song, id: "s", title: "", subtitle: "")]
        await rig.play([song("a"), song("v", video: true)], startAt: 0)
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a", "v"])
        #expect(!asked(rig).contains("aiTag s"))
    }

    @Test func aVideoPlayingOnRepeatOneIsNotSkippedForItsSongVersion() async {
        let rig = await started()
        blockAI(in: rig)
        rig.settings.value.repeatMode = .one
        rig.music.set { $0.aiTagged = ["s"] }
        rig.player.songVersions.found(song("s"), for: "v")
        // Not picked by hand, so only the prefetch hook could skip it
        await rig.play([song("v", video: true), song("b")])
        await land(rig)
        #expect(rig.player.current?.id == "v" && rig.player.isPlaying)
        #expect(!asked(rig).contains("aiTag s"))
    }

    @Test(arguments: [false, true]) func anAIFirstSongIsSkippedOnceAnsweredUnlessItsRowWasTapped(tapped: Bool) async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set { $0.aiTagged = ["a"] }
        await rig.play(songs("a", "b"), startAt: tapped ? 0 : nil)
        await land(rig)
        #expect(rig.player.current?.id == (tapped ? "a" : "b") && rig.player.isPlaying)
        #expect(asked(rig).contains("aiTag a") != tapped, "the Play button's first song is asked about as it starts")
    }

    @Test(arguments: [true, false]) func aSparedArtistOnTheVideoOrItsSongVersionAsksNothing(videoSpared: Bool) async {
        let rig = await started()
        blockAI(in: rig)
        let spared = ArtistRef(id: nil, name: "Spared")
        rig.settings.value.sparedArtists = [spared]
        var video = song("v", video: true)
        var version = song("s")
        if videoSpared { video.artists = [spared] } else { version.artists = [spared] }
        rig.player.songVersions.found(version, for: "v")
        #expect(!rig.player.checkAITag(of: video))
        #expect(rig.player.aiTagLookups.isEmpty)
    }

    @Test func aSongTappedWhileAskedAboutPlaysThoughAI() async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set {
            $0.aiTagged = ["b"]
            $0.held = ["aiTag b"]
        }
        await rig.play(songs("a", "b"), startAt: 0)
        #expect(rig.player.aiTagLookups["b"] != nil)
        rig.player.jump(to: 1)
        await rig.settle()
        await rig.soundStarts()
        rig.music.release("aiTag b")
        await land(rig)
        #expect(rig.player.current?.id == "b" && rig.player.isPlaying)
    }

    @Test func aSongPickedAsAVersionWhileAskedAboutStaysThoughAI() async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set {
            $0.aiTagged = ["s"]
            $0.held = ["aiTag s"]
        }
        await rig.play(songs("a", "s"), startAt: 0)
        #expect(rig.player.aiTagLookups["s"] != nil)
        rig.player.pickVersion(song("s"), for: song("o"))
        rig.music.release("aiTag s")
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a", "s"])
        #expect(!rig.settings.isAITagged(song("s")))
    }

    @Test func nothingIsAskedKnownOffline() async {
        let rig = await started()
        blockAI(in: rig)
        rig.player.downloads.follow(online: false, metered: false)
        #expect(!rig.player.checkAITag(of: song("b")))
        #expect(rig.player.aiTagLookups.isEmpty)
    }

    @Test func anAISongQueuedTwiceIsAskedAboutOnceAndBothGo() async {
        let rig = await started()
        blockAI(in: rig)
        rig.music.set { $0.aiTagged = ["b"] }
        await rig.play(songs("a", "b", "c", "b"), startAt: 0)
        await land(rig)
        #expect(rig.player.queue.items.map(\.id) == ["a", "c"])
        #expect(asked(rig).filter { $0 == "aiTag b" }.count == 1)
    }

    @Test func rapidSkippingCancelsStaleAITagLookups() async throws {
        let rig = await started()
        blockAI(in: rig)
        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        rig.music.set { $0.held = ["aiTag b", "aiTag c"] }
        await rig.play(songs("a", "b", "c", "d"), startAt: 0)
        rig.player.next()
        let bLookup = try #require(rig.player.aiTagLookups["b"]?.task)
        rig.player.next()
        #expect(bLookup.isCancelled)
        #expect(rig.player.aiTagLookups["b"] == nil)
        let cLookup = try #require(rig.player.aiTagLookups["c"]?.task)
        rig.player.next()
        #expect(cLookup.isCancelled)
        #expect(rig.player.aiTagLookups["c"] == nil)
        rig.music.release("aiTag b")
        rig.music.release("aiTag c")
        await land(rig)
    }
}
