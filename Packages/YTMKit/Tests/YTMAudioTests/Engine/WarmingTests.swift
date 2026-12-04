import Foundation
import Testing
@testable import YTMAudio

struct WarmingTests {
    @Test func aWarmUpReadWholePlaysWithNothingAskedAgain() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 480_000))
        let source = RecordingByteSource(MemoryByteSource(files: ["one": file])) { $2 }
        let playback = OfflinePlayback(source: source)
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.warm(item) }
        #expect(await playback.engine.warmWhole(item))
        let asked = source.noted
        #expect(asked == [0..<StreamLoader.warmLength, StreamLoader.warmLength..<Int64(file.count)], "on from the warm-up")
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.5)
        #expect(source.noted == asked, "played from the cache")
    }

    @Test func aGuessIsWarmedBesideTheNextItem() async throws {
        let files = ["one": try Fixtures.opusWebM(Fixtures.signal(frames: 48_000)), "two": try Fixtures.opusWebM(Fixtures.signal(frames: 48_000))]
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        playback.engine.send { $0.warm(one) }
        playback.engine.send { $0.warm(two, guess: true) }
        #expect(await playback.state { [$0.warmed?.item.cacheKey, $0.guessed?.item.cacheKey] } == [one.cacheKey, two.cacheKey])
        playback.engine.send { $0.warm(two) }
        #expect(await playback.state { [$0.warmed?.item.cacheKey, $0.guessed?.item.cacheKey] } == [two.cacheKey, nil], "the guess now next moves over")
    }

    /// The rest held back keeps the read under way
    @Test(arguments: [false, true]) func aWholeReadUnderWayIsKeptOverAnotherWarmUp(cancelled: Bool) async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 480_000))
        let source = GatedByteSource(file: file, gated: StreamLoader.warmLength)
        let playback = OfflinePlayback(source: source)
        let (one, two) = (try AudioItem.fixture("one", length: file.count), try AudioItem.fixture("two", length: file.count))
        let reading = Task { await playback.engine.warmWhole(one) }
        for _ in 0..<1_000 where !(await playback.state { $0.warmed?.whole ?? false }) {
            try await Task.sleep(for: .milliseconds(1))
        }
        playback.engine.send { $0.warm(two) }
        #expect(await playback.state { $0.warmed?.item.cacheKey } == one.cacheKey, "left reading, as its part file would go")
        if cancelled { reading.cancel() } else { source.open() }
        #expect(await reading.value == !cancelled)
        playback.engine.send { $0.warm(two) }
        #expect(await playback.state { $0.warmed?.item.cacheKey } == two.cacheKey, "warmed as ever once the read ends")
    }

    @Test func aWholeReadRefusedPartWayEndsWithoutAFreshURLAndFreesItsSlot() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 480_000))
        let playback = OfflinePlayback(source: MemoryByteSource(files: ["one": file], refuseFrom: StreamLoader.warmLength))
        let (one, two) = (try AudioItem.fixture("one", length: file.count), try AudioItem.fixture("two", length: file.count))
        // A refresh would read it whole, as the fresh URL is never refused
        #expect(!(await playback.engine.warmWhole(one)))
        playback.engine.send { $0.warm(two) }
        #expect(await playback.state { $0.warmed?.item.cacheKey } == two.cacheKey, "warmed as ever once the read fails")
    }
}
