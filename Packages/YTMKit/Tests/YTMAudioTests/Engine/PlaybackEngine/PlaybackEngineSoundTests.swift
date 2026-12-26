import Foundation
import Testing
@testable import YTMAudio

/// The sound unit after the mixer, rendered through the whole engine.
struct PlaybackEngineSoundTests {
    @Test func turnsAQuietItemUpOnlySoFar() async throws {
        // Halved, so boosted 6 dB it stays under the limiter's ceiling
        let (playback, file, item) = try OfflinePlayback.single(Fixtures.signal(frames: 48_000, silence: 200).map { $0 / 2 }, loudnessDB: 12)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.heard(seconds: 0.5)
        let decoded = try DecodableFile(file).decode()
        expectClose(output[480..<24_000], decoded[480...].lazy.map { $0 * PlaybackEngine.maxBoost }, "+6 dB, not +12")
    }

    /// The left side silent once the 50 ms ramp has passed, and the right 3 dB up, keeping the power.
    private func expectRightOnly(_ rendered: (left: [Float], right: [Float]), held: Int, _ file: Data) throws {
        let output = (left: Array(rendered.left.dropFirst(held)), right: Array(rendered.right.dropFirst(held)))
        let decoded = try DecodableFile(file).decode()
        #expect(output.left[..<2_400].contains { abs($0) > 0.01 }, "faded rather than cut")
        #expect(output.left[2_400...].allSatisfy { $0 == 0 }, "the left side silent once 50 ms have passed")
        expectClose(
            output.right[2_400..<24_000], decoded[2_400...].lazy.map { $0 * Float(2).squareRoot() },
            "the right side 3 dB up once the ramp has passed"
        )
    }

    @Test func balanceRampsToOneSide() async throws {
        let (playback, file, item) = try OfflinePlayback.single(Fixtures.signal(frames: 48_000))
        playback.engine.send { $0.graph.setStereo(crossfeed: 0, widen: false, mono: false, balance: 1) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        try expectRightOnly(await playback.renderBoth(seconds: 0.5), held: playback.held, file)
    }

    @Test func keepsTheSoundThroughARebuild() async throws {
        let (playback, file, item) = try OfflinePlayback.single(Fixtures.signal(frames: 48_000))
        playback.engine.send { $0.graph.setStereo(crossfeed: 0, widen: false, mono: false, balance: 1) }
        playback.engine.send { $0.rebuildGraph() }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        try expectRightOnly(await playback.renderBoth(seconds: 0.5), held: playback.held, file)
    }

    @Test func followsTheOutputsRate() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 48_000))
        let playback = OfflinePlayback(files: ["one": file], rate: 44_100)
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.graph.setStereo(crossfeed: 0, widen: false, mono: false, balance: 1) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let rendered = await playback.renderBoth(seconds: 0.5)
        let output = (left: rendered.left.dropFirst(playback.held), right: rendered.right.dropFirst(playback.held))
        #expect(output.left.prefix(2_200).contains { abs($0) > 0.01 })
        #expect(output.left.dropFirst(2_210).allSatisfy { $0 == 0 }, "50 ms at 44.1 kHz, 2,205 frames")
        #expect((output.right.dropFirst(2_210).map(abs).max() ?? 0) > 0.35, "the right side still sounding")
    }

    @Test func limitsABoostedItemToTheCeiling() async throws {
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 48_000).map { $0 * 2.3 }, loudnessDB: 6)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.render(seconds: 1)
        #expect(output.allSatisfy { abs($0) <= Limiter.ceiling + 1e-6 }, "never past -1 dBFS")
        #expect(output.contains { abs($0) > Limiter.ceiling * 0.99 }, "but reaching it")
    }

    @Test func startsASeekFromNoLimiting() async throws {
        // Loud enough for the first half-second that the boost is limited, then under the ceiling.
        let signal = Fixtures.signal(frames: 96_000).enumerated().map { $0 < 24_000 ? $1 * 2.3 : $1 / 2 }
        let (playback, file, item) = try OfflinePlayback.single(signal, loudnessDB: 12)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.4)
        playback.engine.send { $0.seek(to: 1, session: 1) }
        let output = await playback.heard(seconds: 0.3)
        let decoded = try DecodableFile(file).decode(from: 48_000)
        expectClose(
            output[480..<12_000], decoded[480...].lazy.map { $0 * PlaybackEngine.maxBoost },
            "boosted in full, not still held down by what came before"
        )
    }
}
