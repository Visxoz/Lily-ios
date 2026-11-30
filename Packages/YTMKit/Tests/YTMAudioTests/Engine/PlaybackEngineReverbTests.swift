import AVFoundation
import Testing
@testable import YTMAudio

struct PlaybackEngineReverbTests {
    @Test func leavesTheDirectSoundOnTime() async throws {
        let (playback, file, item) = try OfflinePlayback.single(Fixtures.signal(frames: 24_000, silence: 4_800))
        playback.engine.send { $0.setReverb(.mediumRoom) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.render(seconds: 0.25)
        let decoded = try DecodableFile(file).decode()
        func onset(_ samples: [Float]) -> Int? { samples.firstIndex { abs($0) > 0.05 } }
        let (heard, made) = (try #require(onset(output)), try #require(onset(decoded)))
        #expect(abs(heard - made) <= 48, "undelayed, so `held` stays 0 and a skip may blend")
    }

    @Test func turnedOffLeavesTheDecodersSound() async throws {
        let (playback, file, item) = try OfflinePlayback.single(Fixtures.signal(frames: 48_000))
        playback.engine.send { $0.setReverb(.cathedral) }
        playback.engine.send { $0.setReverb(nil) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.render(seconds: 0.5)
        let decoded = try DecodableFile(file).decode()
        #expect(largestError(output[480..<24_000], decoded[480...]) < 1e-6, "out of the path")
    }

    @Test func ringsOnPastTheEndWithinFullScale() async throws {
        // Loud enough to reach the limiter, though not proof it follows the reverb
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 24_000).map { $0 * 2.3 }, loudnessDB: 6)
        playback.engine.send { $0.setReverb(.cathedral) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.render(seconds: 1)
        #expect(output.allSatisfy { abs($0) <= 1 }, "never past full scale")
        #expect((output[30_000...].map(abs).max() ?? 0) > 1e-3, "a tail after the song's 24,000 frames")
    }

    @Test func changesRoomWhilePlaying() async throws {
        func tail(after preset: AVAudioUnitReverbPreset) async throws -> Float {
            let signal = Fixtures.signal(frames: 96_000).enumerated().map { $0 < 48_000 ? $1 : 0 }
            let (playback, _, item) = try OfflinePlayback.single(signal)
            playback.engine.send { $0.setReverb(.mediumRoom) }
            playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
            _ = await playback.render(seconds: 0.25)
            playback.engine.send { $0.setReverb(preset) }
            let output = await playback.render(seconds: 1.5)
            // Half a second past the tone
            return output[60_000...].map(abs).max() ?? 0
        }
        let (room, cathedral) = try await (tail(after: .mediumRoom), tail(after: .cathedral))
        #expect(cathedral > room * 4, "the cathedral's longer tail")
    }

    @Test(arguments: [1.0, 1.25]) func dropsTheTailOnASeek(speed: Double) async throws {
        let signal = Fixtures.signal(frames: 96_000).enumerated().map { $0 < 24_000 ? $1 : 0 }
        let (playback, _, item) = try OfflinePlayback.single(signal)
        playback.engine.send { $0.setSpeed(speed) }
        playback.engine.send { $0.setReverb(.cathedral) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let before = await playback.render(seconds: 0.75)
        let tail = before[30_000...].map(abs).max() ?? 0
        #expect(tail > 1e-3, "the tone's tail ringing into the silence")
        playback.engine.send { $0.seek(to: 1.5, session: 1) }
        let output = await playback.render(seconds: 0.3)
        // Reset leaves about a tenth of the tail, unreset it rings near full
        #expect((output.map(abs).max() ?? 1) < tail / 4, "the silence seeked to, little of the tone before")
    }

    @Test func carriesOnAsItIsTurnedOnAndOff() async throws {
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 144_000))
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        var rendered = await playback.render(seconds: 0.25).count
        for preset in [AVAudioUnitReverbPreset.mediumRoom, nil] {
            // Offline the clock moves only when pinned
            await playback.state { engine in
                engine.pinClock()
                engine.setReverb(preset)
            }
            let output = await playback.render(seconds: 0.25)
            rendered += output.count
            #expect((output[2_400...].map(abs).max() ?? 0) > 0.1, "sounding again after the short gap")
            let position = await playback.pinnedPosition()
            #expect(abs(position * Fixtures.rate - Double(rendered)) < 2_400, "on from where it was, not from the start")
        }
    }
}
