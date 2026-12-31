import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

/// Speeds other than 1x, through the time-pitch or with the pitch moving along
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

    /// Any effect in the way smears the sound, Apple's time-pitch leaving 53 dB here and its varispeed 55, both once
    /// shipped and taken out for it. A song at 1x measures 98
    @Test(arguments: [0.8, 0.9, 1.1, 1.2, 1.3], [44_100.0, 48_000]) func movesThePitchAsCleanlyAsASongPlaysAt1x(speed: Double, rate: Double) async throws {
        let hz = 10_000.0
        let samples = (0..<Int(3 * rate)).flatMap { frame in
            let level = Int32(0.4 * sin(2 * .pi * hz * Double(frame) / rate) * Double(1 << 23)) << 8
            return [level, level]
        }
        let stored = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatFLAC, mFormatFlags: try SourceFormat.losslessFlags(bits: 24), mBytesPerPacket: 0,
            mFramesPerPacket: 4_096, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0
        )
        let files = ["one": try Fixtures.written(samples, as: stored, in: kAudioFileFLACType)]
        let playback = OfflinePlayback(files: files)
        let item = try AudioItem.fixture("one", in: files)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.1)
        // Mid song, as a listener changes it
        await playback.state { engine in
            engine.pinClock()
            engine.setSpeed(speed, keepingPitch: false)
        }
        let start = await playback.pinnedPosition()
        let output = await playback.render(seconds: 1.5)
        let cleanliness = Self.decibelsClean(output[24_000..<72_000], hz: hz * speed)
        #expect(cleanliness > 90, "\(cleanliness) dB")
        let position = await playback.pinnedPosition()
        #expect(abs(position - start - speed * Double(output.count) / Fixtures.rate) < 0.03, "\(position) s of the song")
    }

    @Test func carriesOnAsThePitchIsLetGoAndKeptAgain() async throws {
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 480_000))
        playback.engine.send { $0.setSpeed(1.2) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.5)
        var position = await playback.pinnedPosition()
        for (keeps, speed) in [(false, 1.2), (false, 0.8), (false, 1.3), (true, 0.8), (true, 1), (false, 1), (false, 1.2)] {
            // Offline the clock moves only when pinned
            await playback.state { engine in
                engine.pinClock()
                engine.setSpeed(speed, keepingPitch: keeps)
            }
            let output = await playback.render(seconds: 0.5)
            let expected = position + speed * Double(output.count) / Fixtures.rate
            #expect(peak(output[4_800...]) > 0.1, "sounding again after the short gap")
            position = await playback.pinnedPosition()
            // The time-pitch holds some back as it starts
            #expect(abs(position - expected) < (keeps && speed != 1 ? 0.1 : 0.03), "\(position) for \(expected), on from where it was")
            #expect(await playback.state { !$0.observers.isEmpty }, "still told of a device change")
        }
    }

    /// How far all but a tone of `hz` lies below it, the tone found by least squares
    private static func decibelsClean(_ output: ArraySlice<Float>, hz: Double) -> Double {
        var (ss, cc, sc, sy, cy, yy) = (0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
        for (index, sample) in zip(output.indices, output) {
            let angle = 2 * .pi * hz * Double(index) / Fixtures.rate
            let (s, c, y) = (sin(angle), cos(angle), Double(sample))
            ss += s * s
            cc += c * c
            sc += s * c
            sy += s * y
            cy += c * y
            yy += y * y
        }
        let determinant = ss * cc - sc * sc
        let tone = (sy * (sy * cc - cy * sc) + cy * (cy * ss - sy * sc)) / determinant
        return 10 * log10(tone / max(yy - tone, .leastNormalMagnitude))
    }
}
