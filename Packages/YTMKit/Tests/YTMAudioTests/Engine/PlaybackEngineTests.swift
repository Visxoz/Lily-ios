import Foundation
import Testing
@testable import YTMAudio

struct PlaybackEngineTests {
    private static let firstSamples = Fixtures.signal(frames: 48_000, silence: 200)
    private static let secondSamples = Fixtures.signal(frames: 48_000).map { -$0 }
    var first: [Float] { Self.firstSamples }
    private var second: [Float] { Self.secondSamples }

    /// The engine renders the same samples the decoder gives, past the start's fade-in.
    func expectSame(
        _ output: ArraySlice<Float>, _ expected: ArraySlice<Float>, _ comment: Comment, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(output.count <= expected.count, comment, sourceLocation: sourceLocation)
        expectClose(output, expected, comment, sourceLocation: sourceLocation)
    }

    @Test func playsAnItemToItsExactEnd() async throws {
        let (playback, file, item) = try OfflinePlayback.single(first)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.heard(seconds: 1.5)
        let decoded = try DecodableFile(file).decode()
        expectSame(output[480..<48_000], decoded[480...], "the item as decoded")
        #expect(output[48_000...].allSatisfy { $0 == 0 }, "nothing after its end")
        #expect(playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .finished])
    }

    @Test func followsOnWithNoGap() async throws {
        let (playback, files, one, two) = try OfflinePlayback.pair(first, second)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .gapless, session: 1) }
        let output = await playback.heard(seconds: 2.5)
        let decoded = try DecodableFile("one", in: files).decode() + DecodableFile("two", in: files).decode()
        expectSame(output[480..<96_000], decoded[480...], "the second item's first frame follows the first's last")
        #expect(playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two"), .finished])
    }

    @Test func playsFasterAtASpeedKeepingThePitch() async throws {
        let tone = Fixtures.wave(144_000) { Float(0.4 * sin(Double($0) * 2 * .pi * 440 / Fixtures.rate)) }
        let (playback, _, item) = try OfflinePlayback.single(tone)
        // A speed Settings offers, which `AudioGraph.heldSeconds` is measured for
        playback.engine.send { $0.setSpeed(1.25) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.render(seconds: 0.5)
        let steady = output[12_000..<24_000]
        var crossings = 0
        if steady.count > 1 {
            for index in (steady.startIndex + 1)..<steady.endIndex where (steady[index - 1] < 0) != (steady[index] < 0) {
                crossings += 1
            }
        }
        #expect(abs(crossings - 220) < 22, "still 440 Hz, not the 550 Hz a record would give")
        // Behind the player's frame by what the time-pitch holds, as heard
        let position = await playback.pinnedPosition()
        #expect(abs(position * Fixtures.rate - 1.25 * Double(output.count)) < 1_024, "1.25 s of the song heard each second")
        _ = await playback.render(seconds: 2)
        #expect(playback.events.contains(.finished), "three seconds of the song in 2.4")
    }

    @Test func seeksToTheExactFrame() async throws {
        let (playback, file, item) = try OfflinePlayback.single(Fixtures.signal(frames: 144_000))
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.2)
        playback.engine.send { $0.seek(to: 1.5, session: 1) }
        let output = await playback.heard(seconds: 0.5)
        let decoded = try DecodableFile(file).decode(from: 72_000)
        expectSame(output[480...], decoded[480...], "the item from 1.5 s on")
    }

    @Test func crossfadesWithEqualPower() async throws {
        // The first ends in silence, which is cut, the second's leading silence is cut too.
        // The first is longer than the engine schedules ahead, so the fade is planned in time.
        let ending = Fixtures.signal(frames: 228_000) + Array(repeating: 0, count: 12_000)
        let files = ["one": try Fixtures.opusWebM(ending), "two": try Fixtures.opusWebM(Fixtures.signal(frames: 48_000, silence: 2_000))]
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files, loudnessDB: -6)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .crossfade(0.5, .equalPower), session: 1) }
        // Whole before rendering, which can otherwise schedule past the fade's start before both are in to plan it
        await playback.state { $0.producing?.download }?.value
        await playback.state { $0.next?.download }?.value
        let output = await playback.heard(seconds: 6)
        let outgoing = try DecodableFile("one", in: files).decode()
        let incoming = try DecodableFile("two", in: files).decode()
        // The fade ends where the first item's sound does, and brings in the second's first
        // sound, the codec rings on a little past the one and leads the other.
        let end = (outgoing.lastIndex { abs($0) >= Crossfade.silence } ?? 0) + 1
        let lead = incoming.leadingSound
        #expect(abs(end - 228_000) < 1_000 && abs(lead - 2_000) < 300)
        let length = 24_000
        let start = end - length
        let gain = pow(10, Float(-6) / 20)
        expectSame(output[480..<start], outgoing[480...], "the first item up to the fade")
        var error: Float = 0
        Fixtures.each(0..<length) { frame in
            let angle = Double(frame) / Double(length) * .pi / 2
            let mixed = outgoing[start + frame] * Float(cos(angle)) + incoming[lead + frame] * gain * Float(sin(angle))
            error = max(error, abs(output[start + frame] - mixed))
        }
        #expect(error < 1e-5, "equal-power curves, each item at its own gain")
        let after = incoming[(lead + length)...].map { $0 * gain }
        expectSame(output[end..<end + 10_000], after[...], "the second item on from the fade")
        #expect(playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two"), .finished])
    }

    @Test func automixesHardEndsOverTheBeatlessAim() async throws {
        // Steady noise neither fades out nor builds, and has no beat. Both long enough that neither is halved.
        let files = [
            "one": try Fixtures.opusWebM(Fixtures.noise(frames: 1_008_000, seed: 1)),
            "two": try Fixtures.opusWebM(Fixtures.noise(frames: 672_000, seed: 2)),
        ]
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files, loudnessDB: -6)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .automix, session: 1) }
        let output = await playback.heard(seconds: 27)
        let outgoing = try DecodableFile("one", in: files).decode()
        let incoming = try DecodableFile("two", in: files).decode()
        let end = (outgoing.lastIndex { abs($0) >= Crossfade.silence } ?? 0) + 1
        let lead = incoming.leadingSound
        let length = Int(Automix.blendSeconds * Fixtures.rate)
        expectSame(output[480..<end - length], outgoing[480...], "the first item up to the blend")
        let after = incoming[(lead + length)...].map { $0 * pow(10, Float(-6) / 20) }
        expectSame(output[end..<end + 48_000], after[...], "then the second, its bass back whole")
        #expect(playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two"), .finished])
    }

    @Test func automixesAcrossATempoGapByDroppingOnTheBeat() async throws {
        // Clicks at 120 BPM fading out over their last 10 s into clicks at 160, a 4:3 gap no clock meets
        let fading = clicks(120, seconds: 40).enumerated().map { frame, sample in
            sample * pow(10, -2 * Float(max(frame - 1_440_000, 0)) / 480_000)
        }
        let files = ["one": try Fixtures.opusWebM(fading), "two": try Fixtures.opusWebM(clicks(160, seconds: 30))]
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .automix, session: 1) }
        var output: [Float] = []
        for _ in 0..<380 {
            guard await playback.state({ $0.plan == nil }) else { break }
            output += await playback.render(seconds: 0.1)
        }
        struct Planned: Sendable {
            let start: Int, length: Int, end: Int, opening: Int
            let tail: Automix.Analysis, intro: Automix.Analysis
        }
        let planned = await playback.state { engine -> Planned? in
            guard let plan = engine.plan, let tail = engine.producing?.analyses.tail, let next = engine.next,
                  let intro = next.analyses.intro else { return nil }
            return Planned(
                start: Int(plan.start), length: Int(plan.length), end: Int(tail.end), opening: Int(next.position),
                tail: tail.analysis, intro: intro
            )
        }
        let plan = try #require(planned, "a plan")
        let rate = Fixtures.rate
        let voices = Automix.Voices(
            Sung(), tail: plan.tail, intro: plan.intro, tailEnd: Double(plan.end) / rate, introStart: Double(plan.opening) / rate, rate: rate
        )
        let mix = Automix.plan(tail: plan.tail, intro: plan.intro, rate: rate, room: Int(30 * rate), voices: voices)
        guard case .drop(let at, _) = mix.style else {
            Issue.record("expected a drop, \(mix)")
            return
        }
        #expect(plan.start == plan.end - plan.tail.frames + mix.start && plan.length == mix.frames, "the planner's drop, \(mix)")
        #expect(plan.start + plan.length == plan.end, "nothing of the outgoing skipped")
        // Into the lead-in, the incoming is the one heard
        let mid = plan.start + max(at / 2, 480) + playback.held
        if mid > output.count { output += await playback.render(seconds: Double(mid - output.count) / rate) }
        #expect(await playback.state { $0.heard?.item.id == "two" && $0.fade != nil }, "mid lead-in")
        for _ in 0..<150 {
            guard !playback.events.contains(.finished) else { break }
            output += await playback.render(seconds: 1)
        }
        let heard = Array(output.dropFirst(playback.held))
        let outgoing = try DecodableFile("one", in: files).decode()
        let incoming = try DecodableFile("two", in: files).decode()
        expectSame(heard[480..<plan.start], outgoing[480...], "the first item whole up to the drop")
        let after = incoming[(incoming.leadingSound + plan.length)...]
        expectSame(heard[(plan.start + plan.length)...].prefix(48_000), after, "then the second whole")
        #expect(playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two"), .finished])
    }

    @Test func automixesOverAFadeOutEndingWhereItsSoundDoes() async throws {
        // 40 dB down over the last 10 s of 20, then a second of silence, which is cut.
        let noise = Fixtures.noise(frames: 960_000, seed: 3)
        let fading = Fixtures.wave(noise.count) { frame in
            noise[frame] * pow(10, -2 * Float(max(frame - 480_000, 0)) / 480_000)
        }
        let files = [
            "one": try Fixtures.opusWebM(fading + Array(repeating: 0, count: 48_000)),
            "two": try Fixtures.opusWebM(Fixtures.noise(frames: 672_000, seed: 4)),
        ]
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .automix, session: 1) }
        let output = await playback.heard(seconds: 26)
        let outgoing = try DecodableFile("one", in: files).decode()
        let incoming = try DecodableFile("two", in: files).decode()
        let end = (outgoing.lastIndex { abs($0) >= Crossfade.silence } ?? 0) + 1
        let lead = incoming.leadingSound
        // The blend's length is where the second item carries on after the first's sound ends.
        let after = output[end..<end + 480]
        let firstAfter = after[after.startIndex]
        let length = try #require((432_000...480_000).first { length in
            lead + length < incoming.count
                && abs(firstAfter - incoming[lead + length]) < 1e-6
                && largestError(after, incoming[(lead + length)...]) < 1e-6
        }, "over the fade, 9 to 10 s, ending where the first item's sound does")
        expectSame(output[480..<end - length], outgoing[480...], "the first item up to the blend")
        #expect(playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two"), .finished])
    }

    @Test func plansAgainAfterASeekOnceACushionIsScheduled() async throws {
        let playback = try await plannedBlend(stretched()).playback
        let (planned, ahead) = await playback.state { engine in
            engine.seek(to: 5, session: 1)
            return (engine.plan != nil, engine.aheadFrames)
        }
        #expect(planned && ahead >= Int((PlaybackEngine.aheadSeconds - PlaybackEngine.bufferSeconds) * Fixtures.rate), "\(ahead) frames ahead")
    }

    @Test func dropsTheNextWhenASeekFollowsTheSwitch() async throws {
        let (playback, _, one, two) = try OfflinePlayback.pair(first, second)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .gapless, session: 1) }
        while await playback.state({ $0.producing === $0.heard }) {
            _ = await playback.render(seconds: 0.05)
        }
        playback.engine.send { $0.seek(to: 0.5, session: 1) }
        _ = await playback.render(seconds: 1)
        #expect(playback.events.suffix(2) == [.nextDropped, .finished], "the first item plays out, alone")
    }

    @Test func liftsTheBandsTheEqualiserBoosts() async throws {
        let tones = Fixtures.wave(96_000) { frame in
            let time = Double(frame) / Fixtures.rate
            return Float(0.3 * sin(2 * Double.pi * 62 * time) + 0.3 * sin(2 * Double.pi * 1_000 * time))
        }
        let (playback, _, item) = try OfflinePlayback.single(tones)
        func balance(_ output: [Float]) -> Double {
            let window = output[24_000..<48_000]
            return 10 * log10(goertzel(window, 62) / goertzel(window, 1_000))
        }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let flat = balance(await playback.render(seconds: 1))
        playback.engine.send { $0.setEqualiser(enabled: true, gains: [0, 12, 0, 0, 0, 0, 0, 0, 0, 0]) }
        playback.engine.send { $0.seek(to: 0, session: 1) }
        let boosted = await playback.render(seconds: 1)
        #expect(abs(balance(boosted) - flat - 12) < 1.5, "62 Hz lifted 12 dB against 1 kHz")
        #expect(!boosted.isEmpty && peak(boosted) < 1, "lowered by the boost, so it never clips")
    }

    @Test func pausesWithAFadeAndResumesWhereItLeftOff() async throws {
        let (playback, file, item) = try OfflinePlayback.single(Fixtures.signal(frames: 144_000))
        playback.engine.send { $0.pauseRamp = .milliseconds(40) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let before = await playback.heard(seconds: 0.5)
        // In one go on the engine's queue, so the output's delayed stop lands after the fade however busy the
        // machine running the tests.
        let fade = await playback.state { engine in
            engine.pause()
            return (0..<10).flatMap { _ in OfflinePlayback.piece(engine).left }
        }
        let decoded = try DecodableFile(file).decode()
        // Squared, so at a quarter half way through, after the limiter's delay
        let half = playback.held + Int(PauseFade.seconds * Fixtures.rate) / 2 - 1
        #expect(largestError(fade[(half - 50)...(half + 50)], decoded[(before.count + half - 50)...].lazy.map { $0 / 4 }) < 0.01, "a quarter half way")
        #expect(fade.suffix(100).allSatisfy { $0 == 0 }, "silent once the fade has passed")
        for _ in 0..<250 {
            guard await playback.state({ $0.playerRunning }) else { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        playback.engine.send { $0.resume() }
        let after = await playback.heard(seconds: 0.3)
        #expect(peak(after[..<48]) < 0.01, "fading back in from nothing")
        // The output stopped once the fade ended, so the sound carries on from there.
        let resumed = before.count + playback.held + fade.count
        let lag = bestLag(after[9_600..<10_600], in: decoded, at: resumed + 9_600, search: 1_200)
        #expect(abs(lag) <= 1_024, "no more skipped or repeated than one render: \(lag)")
    }

    @Test func anUnplugIsSilentWithoutTheFade() async throws {
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 144_000))
        playback.engine.send { $0.pauseRamp = .seconds(10) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.heard(seconds: 0.3)
        let after = await playback.state { engine in
            engine.unplugged()
            return (0..<4).flatMap { _ in OfflinePlayback.piece(engine).left }
        }
        #expect(after.dropFirst(playback.held).allSatisfy { $0 == 0 }, "nothing past the limiter's own")
        playback.engine.send { $0.resume() }
        let resumed = await playback.heard(seconds: 0.3)
        #expect(peak(resumed[9_600...]) > 0.2, "playing again once faded in")
    }

    @Test func aSeekWhilePausingStaysSilentAndResumesFromNothing() async throws {
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 144_000))
        // Offline renders only come when asked, so the output mustn't stop before the fade has run.
        playback.engine.send { $0.pauseRamp = .seconds(10) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.heard(seconds: 0.3)
        let paused = await playback.state { engine in
            engine.pause()
            _ = OfflinePlayback.piece(engine)
            engine.seek(to: 1, session: 1)
            return (0..<4).flatMap { _ in OfflinePlayback.piece(engine).left }
        }
        #expect(paused.dropFirst(playback.held).allSatisfy { $0 == 0 }, "silent from the seek, though the fade was barely under way")
        playback.engine.send { $0.resume() }
        let after = await playback.heard(seconds: 0.3)
        // Squared, so a hundredth 20 ms in, where a fade carried on from the pause would be over half
        #expect(peak(after[..<960]) < 0.01, "fading in from nothing")
        #expect(peak(after[9_600...]) > 0.2, "playing again once faded in")
    }

    @Test func startsMutedWithoutFadingDownFromFull() async throws {
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 48_000))
        playback.engine.send { $0.setLevel(0) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.render(seconds: 0.3)
        #expect(output.allSatisfy { $0 == 0 }, "never heard while muted")
        playback.engine.send { $0.setLevel(1) }
        let unmuted = await playback.render(seconds: 0.3)
        #expect(peak(unmuted.suffix(4_800)) > 0.2, "heard once unmuted")
    }

    @Test func aPauseMidSleepFadeNeverSwells() async throws {
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 144_000))
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.heard(seconds: 0.3)
        playback.engine.send { $0.setLevel(0.1) }
        let faded = await playback.heard(seconds: 0.2)
        // As the sleep timer does, pausing then putting the level back for the next play
        let paused = await playback.state { engine in
            engine.pause()
            engine.setLevel(1)
            return (0..<10).flatMap { _ in OfflinePlayback.piece(engine).left }
        }
        #expect(peak(faded.suffix(1_024)) > 0.03, "playing on at a tenth")
        #expect(peak(paused) < 0.05, "never louder than the faded level")
    }

    @Test func pausingNearTheEndStaysOnTheSong() async throws {
        let (playback, _, one, two) = try OfflinePlayback.pair(first, second)
        playback.engine.send { $0.pauseRamp = .milliseconds(40) }
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .gapless, session: 1) }
        _ = await playback.render(seconds: 0.3)
        playback.engine.send { $0.pause() }
        // Past the fade, when the stopped output reports all it had scheduled as played.
        for _ in 0..<250 {
            guard await playback.state({ $0.playerRunning }) else { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let (heard, running) = await playback.state { ($0.heard?.item.id, $0.playerRunning) }
        #expect(!running, "the output stopped")
        #expect(heard == "one", "neither crossed into the next nor finished while paused")
    }

    @Test func normalisesByTheItemsGain() async throws {
        let (playback, file, item) = try OfflinePlayback.single(first, loudnessDB: -6)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.heard(seconds: 0.5)
        let decoded = try DecodableFile(file).decode().map { $0 * pow(10, Float(-6) / 20) }
        expectSame(output[480..<24_000], decoded[480...], "the item at -6 dB")
    }

    @Test func normalisationTurnedOffReachesTheItemPlaying() async throws {
        let (playback, file, item) = try OfflinePlayback.single(Fixtures.signal(frames: 384_000), loudnessDB: -6)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let before = await playback.heard(seconds: 0.25)
        playback.engine.send { $0.normalise = nil }
        let output = before + (await playback.render(seconds: 7.0))
        let decoded = try DecodableFile(file).decode()
        let gain = pow(10, Float(-6) / 20)
        // What was scheduled plays as it was, at least the few seconds the
        // engine keeps ahead, then a buffer glides to the full level.
        let scheduled = Int((PlaybackEngine.aheadSeconds - PlaybackEngine.bufferSeconds) * Fixtures.rate)
        expectSame(output[480..<scheduled], decoded[480..<scheduled].map { $0 * gain }[...], "at -6 dB until then")
        let glided = Int((0.25 + PlaybackEngine.aheadSeconds + 2 * PlaybackEngine.bufferSeconds) * Fixtures.rate)
        expectSame(output[glided...], decoded[glided...], "then as decoded")
        #expect(
            maxStep(output[scheduled..<min(glided + 1, output.count)]) < maxStep(decoded[scheduled..<min(glided + 1, decoded.count)]) + 0.01,
            "with no click"
        )
    }

    @Test func carriesOnFromTheStartAWarmUpFetched() async throws {
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 480_000))
        let source = RecordingByteSource(MemoryByteSource(files: ["one": file])) { $2 }
        let playback = OfflinePlayback(source: source)
        let item = try AudioItem.fixture("one", length: file.count)
        #expect(file.count > StreamLoader.warmLength)
        playback.engine.send { $0.warm(item) }
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let output = await playback.heard(seconds: 0.5)
        while await playback.state({ $0.clock.buffered }) < 1 {
            _ = await playback.render(seconds: 0.1)
        }
        let length = Int64(file.count)
        #expect(source.noted == [0..<StreamLoader.warmLength, StreamLoader.warmLength..<length], "every byte asked for once")
        let decoded = try DecodableFile(file).decode(limit: 24_000)
        expectSame(output[480..<24_000], decoded[480...], "the item from its first byte")
        playback.engine.send { $0.stop(session: 2) }
        #expect(await playback.state({ $0.clock.buffered }) == 0, "nothing heard")
    }

    @Test func carriesOnFromTheBytesANextItemLetGoHadFetched() async throws {
        // Both long enough that neither ends, nor follows on, while the test looks.
        let long = Fixtures.signal(frames: 480_000)
        let files = ["one": try Fixtures.opusWebM(long), "two": try Fixtures.opusWebM(long.map { -$0 })]
        let two = files["two", default: Data()]
        let half = two.count / 2
        let source = StallingByteSource(files: files, stalling: "two", after: half)
        let playback = OfflinePlayback(source: source)
        let one = try AudioItem.fixture("one", in: files)
        let next = try AudioItem.fixture("two", in: files)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(next, .gapless, session: 1) }
        for _ in 0..<1_000 {
            guard await playback.state({ $0.next?.loader.available ?? 0 }) < Int64(half) else { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        // A skip to the queued item, the engine stops, then plays it.
        playback.engine.send { $0.stop(session: 2, output: .changingSong) }
        playback.engine.send { $0.play(next, from: 0, paused: false, session: 3) }
        let output = await playback.heard(seconds: 0.5)
        while await playback.state({ $0.clock.buffered }) < 1 {
            _ = await playback.render(seconds: 0.1)
        }
        let length = Int64(two.count)
        #expect(source.ranges == [0..<length, Int64(half)..<length], "the bytes it had are not asked for again")
        let decoded = try DecodableFile(two).decode(limit: 24_000)
        expectSame(output[480..<24_000], decoded[480...], "the item from its first byte")
    }

    @Test func preparesOutputSilentlyAndLeavesPlayingItemAlone() async throws {
        let (playback, file, item) = try OfflinePlayback.single(Fixtures.signal(frames: 96_000))
        playback.engine.send { $0.prepare() }
        let (running, silent) = await playback.state { engine in
            (engine.graph.engine.isRunning, OfflinePlayback.piece(engine).left)
        }
        #expect(running)
        #expect(silent.allSatisfy { $0 == 0 }, "silenced until play starts")
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        let before = await playback.heard(seconds: 0.5)
        // Calling prepare while already playing must not silence the sound
        playback.engine.send { $0.prepare() }
        let after = await playback.render(seconds: 0.5)
        let decoded = try DecodableFile(file).decode()
        // Past the mixer's smoothing ramp out of silence, then straight on through the second prepare
        expectSame(before[4_800..<24_000], decoded[4_800...], "play unsilenced the prepared output")
        expectSame(after[..<24_000], decoded[before.count...], "second prepare left the playing item alone")
    }

    @Test func preparedOutputStopsWhenIdleAfterKeepingOutput() async throws {
        let playback = OfflinePlayback(files: [:])
        let stillRunning = await playback.state { engine -> Bool in
            engine.prepareIdleAfter = .milliseconds(30)
            engine.prepare()
            engine.stop(session: 1, output: .changingSong)
            engine.prepare()
            return engine.graph.engine.isRunning
        }
        #expect(stillRunning)
        for _ in 0..<250 {
            guard await playback.state({ $0.graph.engine.isRunning }) else { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await playback.state { !$0.graph.engine.isRunning }, "second prepare still shuts down when idle")
    }

    @Test func stalePrepareTimerDoesNotCutPauseRampShort() async throws {
        let (playback, _, item) = try OfflinePlayback.single(Fixtures.signal(frames: 96_000))
        await playback.state { engine in
            engine.prepareIdleAfter = .milliseconds(60)
            engine.pauseRamp = .milliseconds(800)
            engine.prepare()
            engine.play(item, from: 0, paused: false, session: 1)
        }
        _ = await playback.render(seconds: 0.1)
        // Past the stale prepare timer, still inside pause's ramp
        let running = await playback.outputRunning(after: .milliseconds(90)) { $0.pause() }
        #expect(running, "stale prepare timer left pause's ramp alone")
        for _ in 0..<1_000 {
            guard await playback.state({ $0.graph.engine.isRunning }) else { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await playback.state { !$0.graph.engine.isRunning }, "pause stops output once its ramp finishes")
    }

    @Test func failedPlayOpenReSilencesAndStopsPreparedOutput() async throws {
        let playback = OfflinePlayback(files: [:])
        let missing = FileManager.default.temporaryDirectory.appending(path: "missing-\(UUID().uuidString)")
        let item = AudioItem(id: "missing", url: missing, headers: [:], contentLength: 100, cacheKey: "missing", loudnessDB: 0) { _ in
            (url: missing, headers: [:], fetch: nil)
        }
        let runningAfterFailure = await playback.state { engine -> Bool in
            engine.prepareIdleAfter = .milliseconds(30)
            engine.prepare()
            engine.play(item, from: 0, paused: false, session: 1)
            return engine.graph.engine.isRunning
        }
        #expect(runningAfterFailure)
        for _ in 0..<250 {
            guard await playback.state({ $0.graph.engine.isRunning }) else { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await playback.state { !$0.graph.engine.isRunning }, "failed open still shuts the prepared output down")
    }
}

/// Clicks at `bpm` from 0.125 s, over a faint steady floor, which Opus filters out as it does any DC
func clicks(_ bpm: Double, seconds: Double, rate: Double = Fixtures.rate, floor: Float = 0.002) -> [Float] {
    let total = Int(seconds * rate)
    let first = Int(0.125 * rate)
    let width = 0.005 * rate
    let period = 60 / bpm * rate
    var samples = [Float](repeating: floor, count: total)
    samples.withUnsafeMutableBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return }
        // Only visit frames around each click pulse rather than testing every sample in debug builds.
        var beat = 0
        while true {
            let start = max(first, first + Int((Double(beat) * period).rounded(.down)))
            guard start < total else { break }
            let end = min(total, first + Int((Double(beat) * period + width).rounded(.up)) + 1)
            for frame in start..<end where Double(frame - first).truncatingRemainder(dividingBy: period) < width {
                base[frame] = 0.4
            }
            beat += 1
        }
    }
    return samples
}

extension [Float] {
    /// The first frame heard, where a blend trims the incoming's lead to
    var leadingSound: Int { firstIndex { abs($0) >= Crossfade.silence } ?? 0 }
}

/// The power of `samples` at `hz`.
private func goertzel(_ samples: ArraySlice<Float>, _ hz: Double) -> Double {
    let coefficient = 2 * cos(2 * .pi * hz / Fixtures.rate)
    var (previous, earlier) = (0.0, 0.0)
    for sample in samples {
        (previous, earlier) = (Double(sample) + coefficient * previous - earlier, previous)
    }
    return previous * previous + earlier * earlier - coefficient * previous * earlier
}
