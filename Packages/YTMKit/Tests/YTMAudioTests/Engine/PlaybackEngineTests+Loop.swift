import Foundation
import Testing
@testable import YTMAudio

/// A-B loops, each lap exactly as long as the loop, with what followed its end faded out under its start
extension PlaybackEngineTests {
    /// 5 s at -6 dB, so a tail left at another gain shows
    private static let gain = pow(10, Float(-6) / 20)

    private func looped() throws -> (playback: OfflinePlayback, file: Data, item: AudioItem) {
        try OfflinePlayback.single(Fixtures.signal(frames: 240_000), loudnessDB: -6)
    }

    /// The item decoded from `frame`, as a seek there gives it, at `gain`
    private func decoded(_ file: Data, from frame: Int, gain: Float = Self.gain) throws -> [Float] {
        let samples = try DecodableFile(file).decode(from: Int64(frame))
        return Fixtures.wave(samples.count) { samples[$0] * gain }
    }

    /// From `at`, laps of `lap`'s first `length` frames, each fading out what ran on before it, `before` for the
    /// first, the lap's own run past its end after
    private func expectLaps(_ output: [Float], from at: Int, length: Int, lap: [Float], before: ArraySlice<Float>, _ comment: Comment) {
        let fade = Int(PlaybackEngine.fadeInSeconds * Fixtures.rate)
        var error: Float = 0
        Fixtures.each(at..<output.count) { frame in
            let (count, into) = (frame - at).quotientAndRemainder(dividingBy: length)
            let curve = Automix.equalPower(Float(into) / Float(fade))
            let tail: Float = if count == 0 {
                into < before.count ? before[before.startIndex + into] : 0
            } else {
                length + into < lap.count ? lap[length + into] : 0
            }
            error = max(error, abs(output[frame] - (lap[into] * curve.rise + tail * curve.fall)))
        }
        #expect(error < 1e-5, comment)
    }

    @Test func lapsExactlyFadingItsEndUnderItsStart() async throws {
        let (playback, file, item) = try looped()
        playback.engine.send { engine in
            engine.play(item, from: 0, paused: false, session: 1)
            engine.setLoop(1...3, session: 1)
        }
        let output = await playback.heard(seconds: 7.5)
        let first = try decoded(file, from: 0)
        expectSame(output[480..<144_000], first[480..<144_000], "the item up to the loop's end")
        expectLaps(output, from: 144_000, length: 96_000, lap: try decoded(file, from: 48_000), before: first[144_000...], "laps of 2 s")
        let position = await playback.pinnedPosition()
        let heard = Double(48_000 + (output.count - 144_000) % 96_000) / Fixtures.rate
        #expect((1...3).contains(position) && abs(position - heard) < 0.06, "the clock in the lap: \(position)")
        #expect(!playback.events.contains(.finished))
    }

    @Test func clearingPlaysOnFromWhereItIs() async throws {
        let (playback, file, item) = try looped()
        playback.engine.send { engine in
            engine.play(item, from: 0, paused: false, session: 1)
            engine.setLoop(1...3, session: 1)
        }
        let output = await playback.render(seconds: 5)
        // The lap's shorter than the engine schedules ahead, so the next jump's queued and the sound made again
        playback.engine.send { $0.setLoop(nil, session: 1) }
        let after = await playback.heard(seconds: 4.5)
        let at = 48_000 + (output.count - 144_000) % 96_000
        expectSame(after[480..<(240_000 - at)], try decoded(file, from: at)[480...], "on to the end, past the restart's fade-in")
        #expect(playback.events.last == .finished)
    }

    @Test(arguments: [Transition.gapless, .crossfade(1, .equalPower)])
    func aLoopHoldsOffTheNext(_ transition: Transition) async throws {
        let files = ["one": try Fixtures.opusWebM(Fixtures.signal(frames: 144_000)), "two": try Fixtures.opusWebM(Fixtures.signal(frames: 48_000))]
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        // Ending with the song, where it would otherwise move on
        playback.engine.send { engine in
            engine.play(one, from: 0, paused: false, session: 1)
            engine.setLoop(1...3, session: 1)
            engine.setNext(two, transition, session: 1)
        }
        let output = await playback.heard(seconds: 6)
        let lap = try DecodableFile("one", in: files).decode(from: 48_000)
        expectLaps(output, from: 144_000, length: 96_000, lap: lap, before: [], "laps, the tail past the song's end silence")
        #expect(!playback.events.contains(.advanced(id: "two")) && !playback.events.contains(.finished))
        playback.engine.send { $0.setLoop(nil, session: 1) }
        _ = await playback.render(seconds: 4)
        #expect(playback.events.suffix(2) == [.advanced(id: "two"), .finished], "cleared, it plays on into the next")
    }

    @Test func aLoopSetBehindWhatsQueuedCutsItThere() async throws {
        let (playback, file, item) = try looped()
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let before = await playback.render(seconds: 1)
        // What's queued already runs past the new end
        playback.engine.send { $0.setLoop(0.5...2.5, session: 1) }
        let after = await playback.heard(seconds: 3)
        let (at, end) = (before.count, 120_000)
        let carried = try decoded(file, from: at)
        expectSame(after[480..<(end - at)], carried[480..<(end - at)], "on to the new end, past the restart's fade-in")
        expectLaps(after, from: end - at, length: 96_000, lap: try decoded(file, from: 24_000), before: carried[(end - at)...], "then laps")
    }

    @Test func aLoopBehindTheSoundJumpsBackAtOnce() async throws {
        let (playback, _, item) = try looped()
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 3)
        playback.engine.send { $0.setLoop(0.25...2.5, session: 1) }
        _ = await playback.render(seconds: 1)
        let position = await playback.pinnedPosition()
        #expect((0.25...2.5).contains(position), "back in the loop: \(position)")
    }

    @Test(arguments: [ClosedRange<Double>?.none, 1...3])
    func changingALoopWithItsJumpQueued(_ span: ClosedRange<Double>?) async throws {
        let (playback, file, item) = try looped()
        playback.engine.send { engine in
            engine.play(item, from: 0, paused: false, session: 1)
            engine.setLoop(0.5...2.5, session: 1)
        }
        let before = await playback.render(seconds: 1.8)
        let queued = await playback.state { engine in
            guard let heard = engine.heard else { return false }
            return engine.queuedRun(of: heard)?.whole == false
        }
        #expect(queued, "the jump back to 0.5 s is queued")
        playback.engine.send { $0.setLoop(span, session: 1) }
        let after = await playback.heard(seconds: 3)
        let at = before.count
        let carried = try decoded(file, from: at)
        guard span != nil else {
            // Remade back to back, so only the join's 1 ms fade-in differs
            let join = Int(PlaybackEngine.joinFadeInSeconds * Fixtures.rate)
            expectSame(after[join...], carried[join...], "plays on unbroken through the old end")
            return
        }
        expectSame(after[480..<(144_000 - at)], carried[480..<(144_000 - at)], "on to the new end, past the restart's fade-in")
        expectLaps(after, from: 144_000 - at, length: 96_000, lap: try decoded(file, from: 48_000), before: carried[(144_000 - at)...], "laps of the new loop")
    }

    @Test func aLoopsJumpFadesRatherThanClicking() async throws {
        let tone = Fixtures.wave(192_000) { Float(0.5 * sin(Double($0) * 2 * .pi * 110 / Fixtures.rate)) }
        let (playback, _, item) = try OfflinePlayback.single(tone)
        // Mid-wave at the end and not at the start, so a cut would step by about 0.35
        playback.engine.send { engine in
            engine.play(item, from: 0, paused: false, session: 1)
            engine.setLoop(1...3.0125, session: 1)
        }
        let output = await playback.render(seconds: 6)
        let worst = maxStep(output)
        #expect(worst < 0.05, "stepped by \(worst)")
    }

    @Test func aDownloadThatDiesInTheLoopIsReported() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 240_000))
        // Bytes run out about halfway, inside the loop, and every later range is refused
        let playback = OfflinePlayback(source: CutByteSource(file: file, cut: file.count / 2))
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { engine in
            engine.play(item, from: 0, paused: false, session: 1)
            engine.setLoop(1...4, session: 1)
        }
        _ = await playback.render(seconds: 6)
        // Wait for the async event relay to drain the `.failed` event once offline rendering finishes.
        let failed = { playback.events.contains { if case .failed(id: "one", _, _) = $0 { true } else { false } } }
        for _ in 0..<500 {
            guard !failed() else { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(failed(), "\(playback.events)")
    }

    @Test func aSkipToAnotherItemDropsTheLoop() async throws {
        let files = ["one": try Fixtures.opusWebM(Fixtures.signal(frames: 240_000)), "two": try Fixtures.opusWebM(Fixtures.signal(frames: 240_000))]
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        playback.engine.send { engine in
            engine.play(one, from: 0, paused: false, session: 1)
            engine.setLoop(1...3, session: 1)
        }
        _ = await playback.render(seconds: 1)
        playback.engine.send { $0.play(two, from: 0, paused: false, blending: true, session: 2) }
        _ = await playback.render(seconds: 4.5)
        let (loop, position) = await playback.state { engine in
            engine.pinClock()
            return (engine.loop, engine.clock.position(at: 0))
        }
        #expect(loop == nil && position > 3.5, "the new item plays past the old loop's end: \(position)")
    }
}

/// Serves `file` only up to `cut`, refusing any range from there on, fresh URLs too
private struct CutByteSource: ByteSource {
    let file: Data
    let cut: Int

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { continuation in
            guard range.lowerBound < cut else { return continuation.finish(throwing: ByteSourceError.refused) }
            continuation.yield(file.subdata(in: Int(range.lowerBound)..<min(Int(range.upperBound), cut)))
            continuation.finish()
        }
    }
}
