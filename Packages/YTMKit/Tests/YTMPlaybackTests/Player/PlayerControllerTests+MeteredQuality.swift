import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

extension PlayerControllerTests {
    @Test func mobileDataPlaysAtItsOwnQuality() async {
        let rig = await started()
        rig.settings.value.meteredQuality = .low
        #expect(rig.player.streamQuality == .high)
        rig.player.downloads.follow(online: true, metered: true)
        #expect(rig.player.streamQuality == .low)
        rig.player.downloads.follow(online: false, metered: false)
        #expect(rig.player.streamQuality == .low, "kept while offline")
    }

    @Test func aNetworkChangeDropsStreamsResolvedAheadOnlyWhenTheQualitiesDiffer() async {
        let rig = await started().play(songs("a", "b"))
        rig.player.downloads.follow(online: true, metered: true)
        #expect(!rig.player.followQuality(), "the same quality on both")
        #expect(rig.player.prefetcher.has("b"))
        rig.settings.value.quality = .low
        rig.player.apply(rig.settings.value)
        #expect(rig.player.prefetcher.has("b"), "Wi-Fi's quality isn't in force")
        rig.player.downloads.follow(online: true, metered: false)
        #expect(rig.player.followQuality())
        #expect(!rig.player.prefetcher.has("b"), "resolved at mobile data's quality")
    }

    @Test func aPausedLosslessSongLeftForMobileDataKeepsItsPlaceAndItsOnePlay() async {
        let rig = await started().play(songs("losslessmetered", "b"))
        rig.player.stream?.itag = Monochrome.itag
        rig.player.losslessInForce = true
        rig.audio.currentTime = 42
        rig.player.setPaused(true)
        #expect(rig.player.followQuality())
        await rig.settle()
        #expect(!rig.player.isPlaying && rig.player.currentTime == 42 && rig.audio.played.count == 1)
        rig.player.togglePlayPause()
        await rig.settle()
        #expect(rig.audio.played.last?.from == 42 && rig.player.isPlaying)
        await rig.soundStarts()
        #expect(await rig.scrobblers[0].nowPlaying == ["losslessmetered"], "one play")
    }

    @Test func thePlayerFollowsTheNetworkAsItChanges() async {
        let rig = await started()
        rig.settings.value.meteredQuality = .low
        await rig.play(songs("a", "b"))
        #expect(rig.player.prefetcher.has("b"))
        rig.player.downloads.follow(online: true, metered: true)
        await rig.yieldToTasks()
        #expect(rig.player.qualityInForce == .low)
        #expect(!rig.player.prefetcher.has("b"), "resolved on Wi-Fi")
    }

    @Test func asksAgainForASavedStreamOfAnotherQuality() async throws {
        var queue = Queue<Track>(seed: 1)
        queue.set(items: songs("a"), start: 0, shuffle: false)
        for quality: AudioQuality? in [.low, nil] {
            let rig = Rig()
            var snapshot = try #require(SessionSnapshot(queue, position: 0, duration: 200))
            snapshot.stream = .init(stream: FakeMusic.stream("a"), resolved: .now, quality: quality)
            rig.store.save(snapshot, to: .session)
            await rig.player.start()
            await rig.settle()
            #expect(!rig.music.calls.contains("stream a"), "paused launch does not resolve until Play")
            rig.player.togglePlayPause()
            await rig.settle()
            #expect(rig.music.calls.contains("stream a"), "resolved at the quality in force once played")
        }
    }
}
