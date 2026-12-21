import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

struct PrefetcherTests {
    @MainActor @Test func takesALengthOnlyFromYouTubeForASongListedWithout() {
        var tile = song("a")
        tile.duration = nil
        var resolved = FakeMusic.stream("a")
        resolved.duration = 212.6
        #expect(PlayerController.timed(tile, by: resolved)?.duration == 213, "a shelf's tile, matched against YouTube's length")
        #expect(PlayerController.timed(song("a"), by: resolved) == nil, "one listed with its length keeps it")
        resolved.duration = nil
        #expect(PlayerController.timed(tile, by: resolved) == nil, "no length either way, so Monochrome isn't asked")
        for length in [0, -5, .nan, .infinity, 1e300] {
            resolved.duration = length
            #expect(PlayerController.timed(tile, by: resolved) == nil, "no sane length, \(length)")
        }
    }

    @Test func refusesAKeptLosslessCopyWhileTheSongHasAMiss() {
        var lossless = FakeMusic.stream("prefetcher-miss")
        lossless.itag = Monochrome.itag
        #expect(PlayerController.usable(lossless, of: "prefetcher-miss", lossless: true))
        #expect(!PlayerController.usable(lossless, of: "prefetcher-miss", lossless: false), "off stays all YouTube")
        Monochrome.note(.noMatch, for: "prefetcher-miss")
        #expect(!PlayerController.usable(lossless, of: "prefetcher-miss", lossless: true), "as `load` refuses it, so the two can't loop")
        #expect(PlayerController.usable(FakeMusic.stream("prefetcher-miss"), of: "prefetcher-miss", lossless: true), "YouTube's copy still plays")
    }

    @Test func keepsStreamsForThreeHours() {
        var prefetcher = StreamPrefetcher()
        let now = ContinuousClock.now
        prefetcher.store("a", .init(stream: FakeMusic.stream("a"), resolvedAt: now, epoch: prefetcher.epoch), at: now)
        #expect(prefetcher.has("a", at: now + .seconds(3 * 60 * 60 - 1)))
        #expect(!prefetcher.has("a", at: now + .seconds(3 * 60 * 60)), "too old to trust")
        let result13 = prefetcher.take("a", at: now + .seconds(3 * 60 * 60))
        #expect(result13 == nil)
        #expect(!prefetcher.has("a", at: now), "taken, even when stale")
    }

    @Test func keepsALosslessCopyOnlyWhileItsLinkLasts() {
        var prefetcher = StreamPrefetcher()
        let now = ContinuousClock.now
        var lossless = FakeMusic.stream("a")
        lossless.itag = Monochrome.itag
        prefetcher.store("a", .init(stream: lossless, resolvedAt: now, epoch: prefetcher.epoch), at: now)
        #expect(prefetcher.has("a", at: now + .seconds(5 * 60 - 1)))
        #expect(!prefetcher.has("a", at: now + .seconds(5 * 60)), "no end named, so minutes")
        lossless.losslessExpiry = .now + 90
        prefetcher.storePlaying("b", .init(stream: lossless, resolvedAt: now, epoch: prefetcher.epoch), at: now)
        #expect(!prefetcher.has("b", at: now) && prefetcher.held("b") == nil, "its link runs out too soon to start on")
        lossless.losslessExpiry = .now + 60 * 60
        prefetcher.storePlaying("b", .init(stream: lossless, resolvedAt: now, epoch: prefetcher.epoch), at: now)
        #expect(prefetcher.has("b", at: now + .seconds(30 * 60)) && prefetcher.held("b") != nil)
    }

    @Test func holdsThePlayingSongsStreamHoweverOldWhileItIsWhole() {
        var prefetcher = StreamPrefetcher()
        let now = ContinuousClock.now
        let later = now + .seconds(4 * 60 * 60)
        prefetcher.storePlaying("a", .init(stream: FakeMusic.stream("a"), resolvedAt: now, epoch: prefetcher.epoch), at: now)
        #expect(prefetcher.held("a") != nil)
        #expect(prefetcher.held("b") == nil)
        #expect(prefetcher.take("a", at: later) == nil, "too old to resolve ahead from")
        #expect(prefetcher.held("a") != nil, "but still replays from the cache")
        prefetcher.remove("a")
        #expect(prefetcher.held("a") == nil, "one that failed is never replayed")
        prefetcher.storePlaying("a", .init(stream: FakeMusic.stream("a"), resolvedAt: now, epoch: prefetcher.epoch), at: now)
        prefetcher.clear()
        #expect(prefetcher.held("a") == nil, "for the old quality or account")
    }

    @Test func refusesAStreamAskedForBeforeAClear() {
        var prefetcher = StreamPrefetcher()
        let asked = prefetcher.epoch
        prefetcher.clear()
        prefetcher.store("a", .init(stream: FakeMusic.stream("a"), resolvedAt: .now, epoch: asked))
        #expect(!prefetcher.has("a"), "resolved for the old quality or account")
        prefetcher.store("a", .init(stream: FakeMusic.stream("a"), resolvedAt: .now, epoch: prefetcher.epoch))
        #expect(prefetcher.has("a"))
    }

    @Test func keepsAtMostMaxKeptDroppingTheOldestButThePlayingSongs() {
        var prefetcher = StreamPrefetcher()
        let now = ContinuousClock.now
        prefetcher.storePlaying("p", .init(stream: FakeMusic.stream("p"), resolvedAt: now, epoch: prefetcher.epoch), at: now)
        for index in 1...StreamPrefetcher.maxKept {
            let at = now + .milliseconds(index)
            prefetcher.store("\(index)", .init(stream: FakeMusic.stream("\(index)"), resolvedAt: at, epoch: prefetcher.epoch), at: at)
        }
        #expect(prefetcher.has("p"), "the oldest, but playing")
        #expect(!prefetcher.has("1"))
        #expect(prefetcher.has("2") && prefetcher.has("\(StreamPrefetcher.maxKept)"))
        prefetcher.store("2", .init(stream: FakeMusic.stream("2"), resolvedAt: now, epoch: prefetcher.epoch), at: now)
        #expect(prefetcher.has("3"), "storing one kept again drops nothing")
    }

    @Test func dropsAResolveCleared() async {
        var prefetcher = StreamPrefetcher()
        let task = prefetcher.begin("a") { FakeMusic.stream("a") }
        #expect(prefetcher.isPending("a"))
        prefetcher.clear()
        #expect(!prefetcher.isPending("a"))
        let cleared = prefetcher.finish("a", task)
        #expect(!cleared, "its stream is for the old quality")
        let running = prefetcher.begin("b") { FakeMusic.stream("b") }
        let handedOn = prefetcher.takePending("b")
        #expect(handedOn == running)
        let finished = prefetcher.finish("b", running)
        #expect(!finished, "whatever took it keeps it")
    }
}
