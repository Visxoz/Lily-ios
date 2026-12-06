import Foundation
import Testing
@testable import YTMAudio

/// Speeds other than 1x, through the time-pitch
struct PlaybackEngineSpeedTests {
    /// Offline the mixer's ramp can end one render past `pauseRamp`, on device it takes about 25 ms
    private static let offlineRampSlack = 1_024

    @Test func pausesWithoutAClickAtASpeed() async throws {
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 144_000))
        playback.engine.send { $0.setSpeed(1.25) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.5)
        // `pauseRamp` and held sound, rendered in one turn so the delayed stop can't land first
        let (ramp, end) = await playback.state { engine in
            engine.pause()
            let end = Int((0.06 + engine.graph.held / 1.25) * Fixtures.rate) + Self.offlineRampSlack
            return ((0..<(end + 1_023) / 1_024).flatMap { _ in OfflinePlayback.piece(engine).left }, end)
        }
        #expect(ramp.prefix(1_024).contains { abs($0) > 0.01 }, "the sound the time-pitch holds plays on")
        let tail = peak(ramp[(end - 100)..<end])
        #expect(tail < 1e-3, "silent by the time the output stops")
    }

    @Test func shiftsThePitchKeepingTheSpeed() async throws {
        let tone = (0..<144_000).map { Float(0.4 * sin(Double($0) * 2 * .pi * 440 / Fixtures.rate)) }
        let (playback, _, item) = try OfflinePlayback.single(tone)
        playback.engine.send { $0.setPitch(12) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.render(seconds: 0.5)
        let steady = output[12_000..<24_000]
        let crossings = zip(steady, steady.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        #expect(abs(crossings - 440) < 44, "an octave up at 880 Hz")
        // Held sound as at a speed, which heldSeconds should cover
        let position = await playback.pinnedPosition()
        #expect(abs(position * Fixtures.rate - Double(output.count)) < 1_024, "a second of the song heard each second")
    }
}
