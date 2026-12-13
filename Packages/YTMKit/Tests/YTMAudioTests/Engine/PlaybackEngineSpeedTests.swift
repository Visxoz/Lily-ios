import Foundation
import Testing
@testable import YTMAudio

/// Speeds other than 1x, through the time-pitch
struct PlaybackEngineSpeedTests {
    @Test func pausesWithoutAClickAtASpeed() async throws {
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 144_000))
        playback.engine.send { $0.setSpeed(1.25) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.5)
        // The fade, after the time-pitch, then the limiter's delay, rendered in one turn so the delayed stop can't land first
        let end = Int(PauseFade.seconds * Fixtures.rate) + playback.held
        let ramp = await playback.state { engine in
            engine.pause()
            return (0..<(end + 1_023) / 1_024).flatMap { _ in OfflinePlayback.piece(engine).left }
        }
        #expect(ramp.prefix(1_024).contains { abs($0) > 0.01 }, "the sound the time-pitch holds plays on")
        let tail = peak(ramp[(end - 100)..<end])
        #expect(tail < 1e-3, "silent by the time the output stops")
    }

    @Test func lapsInSongTimeAtASpeed() async throws {
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 240_000))
        playback.engine.send { $0.setSpeed(1.25) }
        playback.engine.send { engine in
            engine.play(item, from: 0, paused: false, session: 1)
            engine.setLoop(1...3, session: 1)
        }
        var positions: [Double] = []
        for _ in 0..<20 {
            _ = await playback.render(seconds: 0.25)
            positions.append(await playback.pinnedPosition())
        }
        // Just after a jump the clock may sit what the time-pitch holds short of the start
        let held = await playback.state { $0.graph.held * 1.25 }
        #expect(positions.allSatisfy { $0 <= 3 }, "never past the end: \(positions)")
        #expect(positions.suffix(8).allSatisfy { $0 >= 1 - held - 0.05 }, "lapping after 2.4 s, 3 s of the song: \(positions)")
        #expect(!playback.events.contains(.finished))
    }
}
