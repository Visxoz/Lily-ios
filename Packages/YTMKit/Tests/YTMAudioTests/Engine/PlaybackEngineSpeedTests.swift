import Foundation
import Testing
@testable import YTMAudio

/// Speeds other than 1x, through the time-pitch
struct PlaybackEngineSpeedTests {
    /// Offline the mixer's ramp can end a 1,024 frame render past `pauseRamp`, on a device it takes about 25 ms
    private static let offlineRampSlack = 1_024

    @Test func pausesWithoutAClickAtASpeed() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 144_000))
        let playback = OfflinePlayback(files: ["one": file])
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.setSpeed(1.25) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.5)
        // The engine's wait before the output stops, `pauseRamp` and the held sound, rendered in one go on its queue
        // so the stop can't land first
        let (ramp, end) = await playback.state { engine in
            engine.pause()
            let end = Int((0.06 + engine.graph.held / 1.25) * Fixtures.rate) + Self.offlineRampSlack
            return ((0..<(end + 1_023) / 1_024).flatMap { _ in OfflinePlayback.piece(engine).left }, end)
        }
        #expect(ramp.prefix(1_024).contains { abs($0) > 0.01 }, "the sound the time-pitch holds plays on")
        let tail = ramp[(end - 100)..<end].map(abs).max() ?? 1
        #expect(tail < 1e-3, "silent by the time the output stops")
    }
}
