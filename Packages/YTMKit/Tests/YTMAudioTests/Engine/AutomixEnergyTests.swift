import Foundation
import Testing
@testable import YTMAudio

struct AutomixEnergyTests {
    @Test(arguments: [false, true])
    func keepsAnAudibleStereoEndingWhenChannelsCancel(stereo: Bool) throws {
        let count = Int(2 * Fixtures.rate)
        let left = [Float](repeating: 0.25, count: count)
        var meter = Automix.Meter(rate: Fixtures.rate, frames: count * 2)
        let samples = try #require(MusicSamples(rate: Fixtures.rate, frames: count * 2, stereo: stereo))
        Fixtures.feed(left, piece: count) { channel, size in
            var scratch = [Float](repeating: 0, count: size)
            scratch.withUnsafeMutableBufferPointer { buffer in
                guard let mix = buffer.baseAddress else { return }
                for mid: Float in [0.25, 0] {
                    mix.update(repeating: mid, count: size)
                    let heard = VocalAudio.audibleMix(mix, left: channel, count: size)
                    meter.add(mono: heard, count: size)
                    samples.add(mix, count: size, audible: heard)
                    samples.addSide(left: channel, replacingMono: mix, count: size)
                }
            }
        }
        let energy = try #require(meter.energy(frames: count * 2))
        #expect(energy.cells.allSatisfy { $0 == 200 })
        let result = try #require(samples.finish(frames: count * 2))
        #expect(result.detectionMix.last == 0.25)
        #expect(result.mono.last == (stereo ? 0 : 0.25))
    }

    @Test func followsLocalLevelAcrossChunksAndSampleRates() throws {
        let rate = 44_100.0
        let samples = stereo(4, rate: rate) { $0 < 88_200 ? 0.5 : 0.05 }
        let window = analysed(samples, rate: rate, piece: 317)
        #expect(window.hasEnergy)
        let envelope = try #require(metered(samples, rate: rate).meter.energy(frames: window.frames))
        #expect(window.energy == envelope.cells && window.loudDB == envelope.loudDB)
        #expect(abs(Double(envelope.loudDB) + 6.02) < 0.01)
        #expect(window.energy == analysed(samples, rate: rate).energy)
        #expect(window.relativeDB(at: -1) == 0)
        #expect(window.relativeDB(at: 3 * rate) == -20)
        #expect(window.relativeDB(at: .greatestFiniteMagnitude) == -20)
        #expect(window.relativeDB(at: .nan) == nil)
        let scaled = window.scaled(by: 48_000 / rate)
        #expect(scaled.loudDB == window.loudDB)
        #expect(abs(scaled.energyInterval - window.energyInterval * (48_000 / rate)) < 0.001)
        #expect(scaled.relativeDB(at: 48_000) == 0)
        #expect(scaled.relativeDB(at: 144_000) == -20)
        let data = try JSONEncoder().encode(window)
        #expect(try JSONDecoder().decode(Automix.Analysis.self, from: data) == window)
    }

    @Test func ignoresSilentAndUnmeasuredAudio() {
        let quiet = analysed(stereo(1) { _ in Crossfade.silence / 2 })
        #expect(!quiet.hasEnergy)
        #expect(quiet.relativeDB(at: 0) == nil)
        #expect(Automix.Analysis.empty.energyInterval == 0)
        let partial = analysed(stereo(2) { $0 < 48_000 ? 0 : 0.5 }, frames: 48_000)
        #expect(!partial.hasEnergy)
    }

    @Test func interpolatesBetweenCellCentres() {
        var window = analysed(stereo(1) { _ in 0.5 })
        window.energy = Data([200, 176])
        #expect(window.relativeDB(at: 12_000) == 0)
        #expect(window.relativeDB(at: 24_000) == -6)
        #expect(window.relativeDB(at: 36_000) == -12)
    }

    @Test func boundsCachedEnergyAndUpgradesOlderWindows() throws {
        let json = #"{"frames":48000,"bass":false,"outro":0,"build":0,"endsLoud":true}"#
        let analysis = try JSONDecoder().decode(Automix.Analysis.self, from: Data(json.utf8))
        #expect(!analysis.hasEnergy)
        var older = AutomixAnalyses()
        older.intro = analysis
        var newer = AutomixAnalyses()
        newer.intro = analysed(stereo(1) { _ in 0.5 })
        #expect(newer.merged(with: older).intro?.hasEnergy == true)
        #expect(older.merged(with: newer).intro?.hasEnergy == true)
        var oldEnvelope = newer
        oldEnvelope.intro?.loudDB = nil
        #expect(oldEnvelope.merged(with: newer).intro == newer.intro)
        #expect(newer.merged(with: oldEnvelope).intro == newer.intro)
        oldEnvelope.intro?.loudDB = 1_000
        let invalidLevel = try JSONEncoder().encode(oldEnvelope.intro)
        let restored = try JSONDecoder().decode(Automix.Analysis.self, from: invalidLevel)
        #expect(restored.hasEnergy && restored.loudDB == nil)
        for count in [0, 121] {
            var invalid = analysis
            invalid.energy = Data(repeating: 0, count: count)
            let data = try JSONEncoder().encode(invalid)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(Automix.Analysis.self, from: data) }
        }
    }

    @Test func keepsPickupFadeAt300msWhenQuietTailIsShortAndPreservesAdvance() {
        let rate = Fixtures.rate
        // Drops smoothly to 9.1 s then goes quiet for 0.9 s, too short for `vocalBoundary` to widen `quietTail`.
        var tail = analysed(noise(10) { $0 < 7 ? 1 : ($0 < 9.1 ? Float(pow(10.0, -1.5 * ($0 - 7) / 2.1)) : 0.0003) })
        tail.cues = MusicCues(seconds: 10, vocals: [0..<9.1], bass: [], drums: [], phrases: [], detail: .phrases)
        tail.voice = tail.cues?.voice(rate: rate, frames: tail.frames)
        var intro = analysed(noise(10) { _ in 1 })
        intro.cues = MusicCues(seconds: 10, vocals: [0..<5], bass: [], drums: [], phrases: [], detail: .phrases, confidentOpening: true)
        intro.voice = intro.cues?.voice(rate: rate, frames: intro.frames)
        let voices = Automix.Voices(Sung(), tail: tail, intro: intro, tailEnd: 10, introStart: 0, rate: rate)
        #expect(voices.pickup)
        let quietTail = voices.quietTail ?? 0
        #expect(abs(quietTail - 0.9 * rate) < 0.05 * rate)
        let mix = plan(tail, intro, voices: voices)
        // Stays at 300 ms and only shifts into the quiet tail, never cutting the last vocal.
        #expect(mix.frames == Int(0.3 * rate))
        #expect(mix.start < tail.frames - mix.frames)
        #expect(mix.start >= tail.frames - Int(quietTail.rounded()))
    }

    @Test func skipsBeatlessBassSwapWithoutLocalBassCuesAndRejectsCorruptEchoOrTone() {
        let rate = Fixtures.rate
        let bass = stereo(10) { Float(sin(2 * .pi * 70 * Double($0) / rate)) }
        var tail = analysed(bass)
        tail.beats = nil
        tail.cues = MusicCues(singing: Array(repeating: false, count: 100))
        let intro = tail
        func expectTrade(_ out: Automix.Analysis, _ next: Automix.Analysis, traded: Bool, _ label: String) {
            let voices = Automix.Voices(Sung(), tail: out, intro: next, tailEnd: 10, introStart: 0, rate: rate)
            if case .blend(let trade) = plan(out, next, voices: voices).style {
                #expect((trade != nil) == traded, "\(label)")
            } else {
                Issue.record("expected blend for \(label)")
            }
        }
        expectTrade(tail, intro, traded: false, "neither side has local bass cues")

        // When only one side has local bass cues, it still stays a plain blend.
        var withBass = tail
        withBass.cues = MusicCues(seconds: 10, vocals: [], bass: [0..<10], drums: [], phrases: [], detail: .phrases)
        expectTrade(withBass, intro, traded: false, "only one side has local bass cues")

        // Once both beatless windows have local bass cues, they can trade bass.
        expectTrade(withBass, withBass, traded: true, "both sides have local bass cues")

        // Broken saved `Tone` values (bad length, negative chroma or wild cents) fail to decode.
        for badJSON in [
            #"{"chroma":[1,2,3],"cents":0}"#,
            #"{"chroma":[-1,0,0,0,0,0,0,0,0,0,0,0],"cents":0}"#,
            #"{"chroma":[1,0,0,0,0,0,0,0,0,0,0,0],"cents":150}"#,
        ] {
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(Automix.Tone.self, from: Data(badJSON.utf8)) }
        }

        // A bogus tiny beat period from disk won't trigger an echo out.
        var hard = analysed(noise(8) { _ in 1 })
        hard.beats = Automix.Beats(period: 10, first: 0, downbeat: nil)
        let hardMix = plan(hard, intro, voices: Automix.Voices())
        if case .echo = hardMix.style { Issue.record("corrupt period must not schedule echo") }

        // Meter recovers across flush batches (> 4,096 samples) after a NaN sample.
        let total = 8_192
        var meter = Automix.Meter(rate: rate, frames: total)
        var batch1 = [Float](repeating: 0.25, count: 4_096)
        batch1[100] = .nan
        let batch2 = [Float](repeating: 0.25, count: 4_096)
        meter.add(mono: batch1, count: batch1.count)
        meter.add(mono: batch2, count: batch2.count)
        let checked = meter.analysis(frames: total, seed: nil, voice: nil, tone: nil)
        #expect(checked.hasEnergy && checked.loudDB?.isFinite == true && checked.relativeDB(at: 0)?.isFinite == true)
    }

    @Test func seedChecksDriftAcceptsMicroSwingAndCombinesOctaveDownbeats() throws {
        let rate = Fixtures.rate
        // A slow drift keeps every gap within 10% of 0.35 s so `Automix.grid` accepts it,
        // but it strays past 0.10 beats and `Seed.beats` turns it away.
        let wandering = (0..<24).map { i in 0.5 + Double(i) * 0.35 + 0.06 * sin(Double(i) * 0.45) }
        let raw = try #require(Automix.grid(wandering, []))
        #expect(raw.drift > 0.1 && raw.offset <= 0.08)
        let seed = Automix.Seed(times: wandering, downbeats: [], gap: nil)
        #expect(seed.beats(rate: rate, from: 0, within: Int(12 * rate)) == nil)

        // Subtle ±5.4% groove stays on the grid for even, odd, and missed-beat gap counts.
        for count in [19, 20] {
            var groove: [Double] = [0.5]
            for i in 0..<count {
                groove.append(groove[i] + (i.isMultiple(of: 2) ? 0.527 : 0.473))
            }
            let fitted = try #require(Automix.grid(groove, []))
            #expect(abs(fitted.period - 0.5) < 0.01)
            if count == 19 {
                groove.remove(at: 9)
                let withMiss = try #require(Automix.grid(groove, []))
                #expect(abs(withMiss.period - 0.5) < 0.01)
            }
        }

        // Half-time Apple (80 BPM) folds down onto 160 BPM Beat This! in either order; double-time Apple never folds up.
        let fastBT = Automix.Beats(period: 18_000, first: 0, downbeat: nil, source: .beatThis)
        let slowApple = Automix.Beats(period: 36_000, first: 0, downbeat: 0, source: .music)
        #expect(fastBT.combining(slowApple, frames: Int(30 * rate)).downbeat == 0)
        #expect(slowApple.combining(fastBT, frames: Int(30 * rate)).downbeat == 0)

        let slowBT = Automix.Beats(period: 36_000, first: 0, downbeat: nil, source: .beatThis)
        let fastApple = Automix.Beats(period: 18_000, first: 0, downbeat: 0, source: .music)
        #expect(slowBT.combining(fastApple, frames: Int(30 * rate)).downbeat == nil)

        // Bass-anchored 130 BPM track with hi-hat triplets (> 120 BPM) keeps its 130 BPM beat grid.
        let tripletTrack = mixed([
            kicks(130, 20) { _ in 0.6 },
            taps(130, 3, 20) { _ in 0.3 },
        ])
        let tripletBeats = try #require(analysed(tripletTrack).beats)
        #expect(abs(60 * rate / tripletBeats.period - 130) < 2)
    }

    @Test func bassShelfLiftStaysFlatAtMaxLiftAndPreservesDCStateAcrossBlocks() {
        let rate = Fixtures.rate
        let frames = 4_800
        // A 160 Hz sine right on the shelf corner at max bass lift should sit at Butterworth |H| = 2.5.
        let corner = (0..<frames).map { Float(sin(2 * .pi * Automix.bassHz * Double($0) / rate)) }
        let dc = [Float](repeating: 0.25, count: frames)
        let mixer = Automix.Mixer(frames: frames, style: .blend(trade: (at: 4_000, length: 400)), rate: rate)
        let out = mixer.mixed(StereoBuffer(dc), StereoBuffer(dc), gains: (1, 1))
        // Split into small chunks so `Stage.flush` runs on steady DC (`z0 == 0, z1 != 0`).
        let split = Automix.Mixer(frames: frames, style: .blend(trade: (at: 4_000, length: 400)), rate: rate)
        var splitLeft: [Float] = []
        splitLeft.reserveCapacity(frames)
        for at in stride(from: 0, to: frames, by: 128) {
            let chunk = StereoBuffer(Array(dc[at..<min(at + 128, frames)]))
            splitLeft.append(contentsOf: split.mixed(chunk, chunk, at: at, gains: (1, 1)).left)
        }
        let maxDiff = zip(out.left, splitLeft).map { abs($0 - $1) }.max() ?? 1
        #expect(maxDiff < 1e-5)

        // Inside `maxBassLift` (`4_050..<4_200`), a flat Butterworth shelf peaks near 0.60 rather than spiking or dropping out.
        let cornerMix = Automix.Mixer(frames: frames, style: .blend(trade: (at: 4_400, length: 400)), rate: rate)
        let cornerOut = cornerMix.mixed(nil, StereoBuffer(corner), gains: (1, 1))
        let peak = cornerOut.left[4_050..<4_200].map(abs).max() ?? 0
        #expect(peak > 0.45 && peak < 0.70)

        // Stage.flush and mixEcho recover cleanly to finite audio after a NaN input sample.
        var badBlock = [Float](repeating: 0.25, count: 256)
        badBlock[10] = .nan
        let goodBlock = [Float](repeating: 0.25, count: 256)
        let blendRecover = Automix.Mixer(frames: 512, style: .blend(trade: (at: 200, length: 100)), rate: rate)
        _ = blendRecover.mixed(StereoBuffer(badBlock), StereoBuffer(badBlock), at: 0)
        let blendAfter = blendRecover.mixed(StereoBuffer(goodBlock), StereoBuffer(goodBlock), at: 256)
        #expect(blendAfter.left.allSatisfy(\.isFinite) && blendAfter.right.allSatisfy(\.isFinite))

        let echoBeat = 512
        var echoBad = [Float](repeating: 0.25, count: echoBeat)
        echoBad[10] = .nan
        let echoSilence = [Float](repeating: 0, count: echoBeat)
        let echoRecover = Automix.Mixer(frames: echoBeat * 3, style: .echo(beat: echoBeat), rate: rate)
        _ = echoRecover.mixed(StereoBuffer(echoSilence), StereoBuffer(echoBad), at: 0)
        let echoRepeat = echoRecover.mixed(StereoBuffer(echoSilence), StereoBuffer(echoSilence), at: echoBeat)
        #expect(echoRepeat.left.allSatisfy(\.isFinite) && echoRepeat.right.allSatisfy(\.isFinite))
    }

    @Test func preservesToneOnMerge() throws {
        let cues = try #require(MusicCues(seconds: 6, vocals: [], bass: [], drums: [], phrases: [2], detail: .phrases))
        let tone = Automix.Tone(chroma: [1, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0], cents: 0)
        var a = analysed(noise(6) { _ in 0.25 })
        a.cues = cues
        a.beats = Automix.Beats(period: 24_000, first: 0, downbeat: nil, source: .beatThis)
        var withoutTone = a
        withoutTone.tone = nil
        var withTone = a
        withTone.tone = tone
        let merged = AutomixAnalyses(intro: withTone).merged(with: AutomixAnalyses(intro: withoutTone))
        #expect(merged.intro?.tone == tone)
    }
}
