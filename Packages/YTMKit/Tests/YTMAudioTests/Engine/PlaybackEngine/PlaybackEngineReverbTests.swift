import AVFoundation
import Testing
@testable import YTMAudio

struct PlaybackEngineReverbTests {
    @Test func leavesTheDirectSoundOnTime() async throws {
        let (playback, file, item) = try OfflinePlayback.single(Fixtures.signal(frames: 24_000, silence: 4_800))
        playback.engine.send { $0.setReverb(.mediumRoom) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.heard(seconds: 0.25)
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
        let output = await playback.heard(seconds: 0.5)
        let decoded = try DecodableFile(file).decode()
        expectClose(output[480..<24_000], decoded[480...], "out of the path")
    }

    @Test func ringsOnPastTheEndWithinFullScale() async throws {
        // Loud enough to reach the limiter, not proof it follows the reverb
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 24_000).map { $0 * 2.3 }, loudnessDB: 6)
        playback.engine.send { $0.setReverb(.cathedral) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.render(seconds: 1)
        #expect(output.allSatisfy { abs($0) <= 1 }, "never past full scale")
        #expect(peak(output[30_000...]) > 1e-3, "a tail after the song's 24,000 frames")
    }

    @Test func changesRoomWhilePlaying() async throws {
        func tail(after preset: AVAudioUnitReverbPreset) async throws -> Float {
            let signal = cut(96_000, after: 48_000)
            let (playback, _, item) = try OfflinePlayback.single(signal)
            playback.engine.send { $0.setReverb(.mediumRoom) }
            playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
            _ = await playback.render(seconds: 0.25)
            playback.engine.send { $0.setReverb(preset) }
            let output = await playback.render(seconds: 1.5)
            // Half a second past the tone
            return peak(output[60_000...])
        }
        let (room, cathedral) = try await (tail(after: .mediumRoom), tail(after: .cathedral))
        #expect(cathedral > room * 4, "the cathedral's longer tail")
    }

    /// `frames` of the signal, silent after `end`
    private func cut(_ frames: Int, after end: Int) -> [Float] {
        let signal = Fixtures.signal(frames: frames)
        return Fixtures.wave(frames) { $0 < end ? signal[$0] : 0 }
    }

    private func tail(mix: Float, rebuilt: Bool = false) async throws -> Float {
        let signal = cut(48_000, after: 24_000)
        let (playback, _, item) = try OfflinePlayback.single(signal)
        playback.engine.send { $0.setReverb(.mediumHall) }
        playback.engine.send { $0.graph.setReverbMix(mix) }
        if rebuilt { playback.engine.send { $0.rebuildGraph() } }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.render(seconds: 0.75)
        return peak(output[30_000...])
    }

    @Test func theMixScalesTheSpaceAndNoneIsDry() async throws {
        // The unit crossfades dry and wet rather than adding wet, so it's the order that holds, not Windows' 6 dB steps
        let (none, quarter, half, full) = try await (tail(mix: 0), tail(mix: 0.25), tail(mix: 0.5), tail(mix: 1))
        #expect(full > half && half > quarter, "\(quarter) \(half) \(full)")
        #expect(none < quarter / 20, "no space heard at 0, \(none)")
    }

    @Test func keepsTheMixThroughARebuild() async throws {
        let (none, half) = try await (tail(mix: 0, rebuilt: true), tail(mix: 0.5, rebuilt: true))
        #expect(none < half / 20, "still dry after a route change, \(none)")
    }

    @Test(arguments: [1.0, 1.25]) func dropsTheTailOnASeek(speed: Double) async throws {
        let signal = cut(96_000, after: 24_000)
        let (playback, _, item) = try OfflinePlayback.single(signal)
        playback.engine.send { $0.setSpeed(speed, keepingPitch: true) }
        playback.engine.send { $0.setReverb(.cathedral) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let before = await playback.render(seconds: 0.75)
        let tail = peak(before[30_000...])
        #expect(tail > 1e-3, "the tone's tail ringing into the silence")
        playback.engine.send { $0.seek(to: 1.5, session: 1) }
        // Past what the limiter fades out from before the seek
        let output = await playback.heard(seconds: 0.3)
        // Reset leaves about a tenth of the tail, unreset it rings near full
        #expect(!output.isEmpty && peak(output) < tail / 4, "the silence seeked to, little of the tone before")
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
            #expect(peak(output[2_400...]) > 0.1, "sounding again after the short gap")
            let position = await playback.pinnedPosition()
            #expect(abs(position * Fixtures.rate - Double(rendered)) < 2_400, "on from where it was, not from the start")
        }
    }
}
