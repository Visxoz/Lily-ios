import Foundation
import Testing
@testable import YTMAudio

/// Rounded to nearest as Windows' is, where `Float.pi` rounds towards zero, so the signals match its sample for sample
private let tau = Float(2 * Double.pi)

/// Interleaved stereo `length` seconds long, as the Windows tests write their signals, each sample `at(frame)`
func stereo(_ length: Double, _ at: (Int) -> Float) -> [Float] {
    (0..<Int(length * Fixtures.rate) * 2).map { at($0 / 2) }
}

/// Interleaved stereo a channel each
private func split(_ samples: [Float]) -> (left: [Float], right: [Float]) {
    let frames = samples.count / 2
    return ((0..<frames).map { samples[2 * $0] }, (0..<frames).map { samples[2 * $0 + 1] })
}

/// Interleaved stereo measured `piece` frames at a time, as the engine feeds it, and analysed up to `frames`, the
/// beat model's `seed` taken as it is
func analysed(
    _ samples: [Float], piece: Int = .max, frames: Int? = nil, seed: Automix.Beats? = nil, voice: Automix.Voice? = nil, tone: Automix.Tone? = nil
) -> Automix.Analysis {
    let (left, right) = split(samples)
    var meter = Automix.Meter(rate: Fixtures.rate, frames: left.count)
    for at in stride(from: 0, to: left.count, by: piece) {
        let range = at..<(at + min(piece, left.count - at))
        let held = StereoBuffer(Array(left[range]), Array(right[range]))
        withExtendedLifetime(held) { meter.add(held.channels, count: held.count) }
    }
    return meter.analysis(frames: frames ?? meter.frames, seed: seed, voice: voice, tone: tone)
}

func seconds(_ frames: Double) -> Double {
    frames / Fixtures.rate
}

func tempo(_ beats: Automix.Beats) -> Double {
    60 / seconds(beats.period)
}

func plan(_ tail: Automix.Analysis, _ intro: Automix.Analysis, voices: Automix.Voices = Automix.Voices()) -> Automix.Mix {
    Automix.plan(tail: tail, intro: intro, rate: Fixtures.rate, room: .max, voices: voices)
}

/// Rust's `rem_euclid`, never negative, as a phase before the first beat still lands within a period
private func euclid(_ x: Double, _ period: Double) -> Double {
    let remainder = x.truncatingRemainder(dividingBy: period)
    return remainder < 0 ? remainder + period : remainder
}

/// Stereo clicks at `bpm` from `offset` seconds
func clicks(_ bpm: Double, from offset: Double, for length: Double) -> [Float] {
    let frames = Int(length * Fixtures.rate)
    let period = 60 / bpm * Fixtures.rate
    var samples = [Float](repeating: 0, count: frames * 2)
    var at = offset * Fixtures.rate
    while Int(at) < frames {
        let start = Int(at)
        for frame in start..<min(start + 240, frames) {
            samples[frame * 2] = 0.8
            samples[frame * 2 + 1] = 0.8
        }
        at += period
    }
    return samples
}

/// Steady stereo noise at `gain(t)`, `t` in seconds, each channel drawn on its own
func noise(_ length: Double, _ gain: (Double) -> Float) -> [Float] {
    let draw = Fixtures.white(1)
    return stereo(length) { draw() * gain(Double($0) / Fixtures.rate) }
}

/// `samples` scaled by `gain(t)`, `t` in seconds
func shaped(_ samples: [Float], _ gain: (Double) -> Float) -> [Float] {
    samples.enumerated().map { i, sample in sample * gain(Double(i / 2) / Fixtures.rate) }
}

/// `samples` silenced outside `range`, in seconds
func gated(_ samples: [Float], _ range: Range<Double>) -> [Float] {
    shaped(samples) { range.contains($0) ? 1 : 0 }
}

func mixed(_ parts: [[Float]]) -> [Float] {
    parts[0].indices.map { i in parts.reduce(Float(0)) { $0 + $1[i] } }
}

/// A sine at `hz` and `gain`, in stereo
func bass(_ hz: Float, _ length: Double, _ gain: Float) -> [Float] {
    stereo(length) { frame in
        let phase: Float = tau * hz * Float(frame) / Float(Fixtures.rate)
        return gain * sin(phase)
    }
}

/// A sawtooth at `hz` and `gain`, in stereo
func saw(_ hz: Float, _ length: Double, _ gain: Float) -> [Float] {
    stereo(length) { frame in
        let cycles: Float = hz * Float(frame) / Float(Fixtures.rate)
        return gain * (2 * (cycles - cycles.rounded(.towardZero)) - 1)
    }
}

/// A kick at `bpm` from 0.13 s, the `k`th at `gain(k)`, a falling 60 Hz thump over 150 ms
func kicks(_ bpm: Double, _ length: Double, _ gain: (Int) -> Float) -> [Float] {
    let period = 60 / bpm
    return stereo(length) { frame in
        let t = Double(frame) / Fixtures.rate - 0.13
        guard t >= 0 else { return 0 }
        let since = Float(euclid(t, period))
        let decay: Float = exp(-since / 0.05)
        let phase: Float = tau * 60 * since
        return gain(Int(t / period)) * decay * sin(phase)
    }
}

/// Hats or snares, noise bursts fading over 30 ms, `perBeat` to a beat at `bpm` from 0.13 s, the `k`th at `gain(k)`
func taps(_ bpm: Double, _ perBeat: Double, _ length: Double, _ gain: (Int) -> Float) -> [Float] {
    let step = 60 / bpm / perBeat
    let draw = Fixtures.white(7)
    return stereo(length) { frame in
        let x = draw()
        let t = Double(frame) / Fixtures.rate - 0.13
        guard t >= 0 else { return 0 }
        let decay: Float = exp(-Float(euclid(t, step)) / 0.03)
        return gain(Int(t / step)) * decay * x
    }
}

/// Kicks as `kicks` plays them over a little noise, each bar's `phase`th beat of four accented
func accented(_ bpm: Double, _ length: Double, _ phase: Int) -> [Float] {
    mixed([kicks(bpm, length) { $0 % 4 == phase ? 0.6 : 0.25 }, noise(length) { _ in 0.05 }])
}

/// The blend, in seconds, from `tail` into a steady loud intro
func blendSeconds(_ tail: [Float]) -> Double {
    let intro = analysed(noise(12) { _ in 1 })
    return seconds(Double(plan(analysed(tail), intro).frames))
}

/// How far `at` lies from the nearest of `every` from `from`, in seconds
func offGrid(_ at: Double, _ from: Double, _ every: Double) -> Double {
    let phase = euclid(at - from, every)
    return min(phase, every - phase)
}

/// Whether `beats` holds `bpm`, folded by octaves, with a beat on one from 0.13 s
func onTheBeat(_ beats: Automix.Beats?, _ bpm: Double) -> Bool {
    beats.map { abs(Automix.fold(tempo($0), to: bpm) - bpm) / bpm < 0.003 && offGrid(seconds($0.first), 0.13, 60 / bpm) < 0.012 } ?? false
}

/// 40 dB down over the last 10 s of 20
func fadeOut(_ t: Double) -> Float {
    let exponent = -2 * Float(max(t - 10, 0) / 10)
    return pow(10, exponent)
}

/// 40 dB down over the last 16 s of 20, so the blend runs long
func longFade(_ t: Double) -> Float {
    let exponent = -2 * Float(max(t - 4, 0) / 16)
    return pow(10, exponent)
}

func fadedClicks(_ bpm: Double) -> [Float] {
    shaped(clicks(bpm, from: 0.21, for: 20), longFade)
}

/// Bars of 2.5 s, every other 12 dB down
func bars(_ t: Double) -> Float {
    Int(t / 2.5).isMultiple(of: 2) ? 1 : 0.25
}

/// The outgoing item's last lyric line ending `last` seconds before its end, and the incoming's first word `first` seconds in
func voices(_ last: Double, _ first: Double) -> Automix.Voices {
    Automix.Voices(last: last * Fixtures.rate, first: first * Fixtures.rate, timed: true)
}

private let styles: [Automix.Style] = [.crossfade, .blend(trade: (2_000, 500)), .sweep(skew: false), .sweep(skew: true), .echo(beat: 1_100)]

struct AutomixTests {
    @Test func leavesATempoThatWanders() {
        let step = clicks(120, from: 0.13, for: 10) + clicks(123, from: 0, for: 10)
        #expect(analysed(step).beats == nil, "a step")
        // Or speeds up throughout, landing the grid's end off the beat
        let frames = 20 * Int(Fixtures.rate)
        var ramp = [Float](repeating: 0, count: frames * 2)
        var t = 0.13
        while t < 20 {
            let at = Int(t * Fixtures.rate)
            for sample in (at * 2)..<(min(at + 240, frames) * 2) {
                ramp[sample] = 0.8
            }
            t += 60 / (120 + 2 * t / 20)
        }
        #expect(analysed(ramp).beats == nil, "a ramp")
    }

    @Test func hearsNoBeatInAFewHits() {
        // Two tom hits over a pad, their gap as regular as any tempo
        var samples = mixed([bass(220, 12, 0.2), noise(12) { _ in 0.002 }])
        for at in [5.0, 5.6] {
            let from = Int(at * Fixtures.rate) * 2
            for i in 0..<24_000 {
                let since = Float(i / 2)
                let decay: Float = exp(-since / 4_800)
                let phase: Float = tau * 110 * since / Float(Fixtures.rate)
                samples[from + i] += 0.8 * decay * sin(phase)
            }
        }
        #expect(analysed(samples).beats == nil)
    }

    @Test func prefersAPhraseOfFourOrEightBars() {
        let bar = 2 * Fixtures.rate
        // Blends a beat apart through 0, and a bar apart through 0.3 of one reaching the first downbeat at `first`
        func sync(first: Double?) -> Automix.Sync {
            let beats = { (downbeat: Double?) in Automix.Beats(period: bar / 4, first: 0, downbeat: downbeat) }
            return Automix.Sync(out: beats(first.map { $0 - 0.3 * bar }), next: beats(first), end: 0, speed: 1, ramp: 0, longest: 20 * Fixtures.rate)
        }
        // The length picked, and 0 on the beat, 1 on the bar, 2 a phrase, the singing allowing `sung` bars, unknown singing capped at 4
        func pick(_ sync: Automix.Sync, _ want: Double, sung: Double = .infinity, keys: Automix.Harmony = .unknown) -> [Double]? {
            sync.pick(shortest: 3 * Fixtures.rate, sung: sung * bar, unsung: 4 * bar, want: want * bar, keys: keys)
                .map { [$0.length, $0.landing == .beat ? 0 : $0.landing == .bar ? 1 : 2] }
        }
        let onBar = { (k: Double, landing: Double) in [0.3 * bar + k * bar, landing] }
        #expect(pick(sync(first: 0), 3) == onBar(4, 2), "a phrase of 4 bars, the singing unknown")
        #expect(pick(sync(first: 0), 3, sung: 9) == onBar(8, 2), "of 8 where it is known")
        #expect(pick(sync(first: 0), 3, sung: 9, keys: .apart) == onBar(4, 2), "of 4 as if unknown where the keys are apart")
        #expect(pick(sync(first: 0), 3, sung: 3) == onBar(2, 1), "the nearest where no phrase fits")
        #expect(pick(sync(first: 0), 3, sung: 4.2) == onBar(3, 1), "a phrase fits, but no length on the bar reaches it")
        #expect(pick(sync(first: 0), 5.2) == onBar(5, 2), "but not by over half a bar")
        #expect(pick(sync(first: 0), 4.5) == onBar(4, 2))
        #expect(pick(sync(first: 3.5 * bar), 3) == onBar(4, 2), "reaching the first downbeat")
        #expect(pick(sync(first: nil), 3.6) == [3.5 * bar, 0], "on the beat")
    }

    @Test func meetsANearTempoByVarispeed() throws {
        for bpm in [117.0, 124] {
            let tail = fadedClicks(120)
            let intro = analysed(clicks(bpm, from: 0.05, for: 12))
            let next = try #require(intro.beats)
            let mix = plan(analysed(tail), intro)
            let (start, curve) = try #require(mix.warp, "varispeed")
            #expect(abs(curve.speed - bpm / 120) < 0.002, "\(mix)")
            #expect(curve.ramp >= Automix.rampSeconds * Fixtures.rate * 0.95, "\(mix)")
            let ramp = Int(curve.ramp)
            // From `reach` before `start`, which pass as they are, as the engine reads it
            let skip = Varispeed.reach + ramp
            let warped = curve.read(split(tail), from: start - Varispeed.reach, frames: skip + mix.frames)
            // The blend at the incoming's tempo, its beats on the incoming's
            let blend = try #require(analysed(zip(warped.left[skip...], warped.right[skip...]).flatMap { [$0, $1] }).beats)
            #expect(abs(blend.period / next.period - 1) < 0.002, "\(bpm): \(blend) for \(next)")
            let off = offGrid(seconds(blend.first), seconds(next.first), seconds(next.period))
            #expect(off < 0.004, "\(bpm): \(off) s off the beat")
            // Ending as the tail does
            let last = Double(start) + curve.songFrames(Double(ramp + mix.frames))
            #expect(abs(last - Double(tail.count / 2)) < 2, "\(last)")
        }
    }

    @Test func keepsTheVarispeedAndBlendWithinTheRoomLeft() {
        let tail = analysed(fadedClicks(120))
        let intro = analysed(clicks(124, from: 0.05, for: 12))
        // All shorter than the tail, so each bounds it, 6 s leaves too little after the ramp to blend
        let warps = [6.0, 10, 14].count { seconds in
            let room = Int(seconds * Fixtures.rate)
            let mix = Automix.plan(tail: tail, intro: intro, rate: Fixtures.rate, room: room, voices: Automix.Voices())
            #expect(mix.frames <= room, "\(seconds) s: \(mix)")
            guard let (start, _) = mix.warp else { return false }
            #expect(start - Varispeed.reach >= tail.frames - room, "\(seconds) s: its taps reach back no further")
            return true
        }
        #expect(warps == 2, "sped up within 10 and 14 s")
    }

    @Test func readsWhereEachSongIsSung() {
        // 3 s windows, heard sung from 0.5 s to 2 s
        let heard = { (voice: Automix.Voice?) in analysed(stereo(3) { _ in 0 }, voice: voice) }
        let (sungOver, unknown, unsung) = (heard(.sung(first: 0.5 * Fixtures.rate, last: 2 * Fixtures.rate)), heard(nil), heard(.unsung))
        let voices = { (sung: Sung, tail: Automix.Analysis, intro: Automix.Analysis) in
            Automix.Voices(sung, tail: tail, intro: intro, tailEnd: 180, introStart: 0.8, rate: Fixtures.rate)
        }
        let read = voices(Sung(current: [10..<12, 170..<176], next: [0.2..<0.5, 2..<3]), sungOver, sungOver)
        #expect(read.last == 4 * Fixtures.rate, "the lyrics over the voice heard")
        #expect(read.first == 1.2 * Fixtures.rate, "past the cut silence")
        #expect(read.longest(speed: 1, rate: Fixtures.rate) == (5.2 + Automix.sungSlackSeconds) * Fixtures.rate, "slack for the line held past its singing")
        #expect(voices(Sung(), unknown, unknown).longest(speed: 1, rate: Fixtures.rate) == nil)
        let noWords = voices(Sung(current: [], next: [0.2..<0.5]), unknown, unknown)
        #expect(noWords.last == nil && noWords.first == nil, "no words left")
        let fromSound = voices(Sung(), sungOver, sungOver)
        #expect(fromSound.last == Fixtures.rate && fromSound.first == 0.5 * Fixtures.rate, "the voice heard where there are no lyrics")
        #expect(fromSound.longest(speed: 1, rate: Fixtures.rate) == 1.5 * Fixtures.rate, "no slack, as heard windows bound the singing")
        let clear = voices(Sung(current: [], next: [0.2..<0.5]), unsung, unsung)
        #expect(clear.last == 3 * Fixtures.rate && clear.first == 3 * Fixtures.rate, "no voice heard in either window")
    }

    @Test func tradesTheBassRatherThanSummingIt() {
        let sine = { (phase: Float) in
            StereoBuffer((0..<48_000).map { i -> Float in
                let angle: Float = tau * 50 * Float(i) / 48_000 + phase
                return sin(angle)
            })
        }
        let mixer = Automix.Mixer(frames: 48_000, style: .blend(trade: (24_000, 4_800)), rate: Fixtures.rate)
        let peak = mixer.mixed(sine(0.3), sine(0)).left.map(abs).max() ?? 0
        // Equal-power curves alone would sum the two near 1.4
        #expect(peak < 1.05, "peaked at \(peak)")
    }

    @Test func endsEveryStyleOnTheIncomingWhole() {
        let incoming = StereoBuffer(Array(repeating: 0.5, count: 4_800), Array(repeating: -0.25, count: 4_800))
        let outgoing = StereoBuffer(Array(repeating: 0.9, count: 4_800))
        for style in styles {
            let out = Automix.Mixer(frames: 4_800, style: style, rate: Fixtures.rate).mixed(incoming, outgoing)
            let last = (out.left[4_799], out.right[4_799])
            #expect(abs(last.0 - 0.5) < 1e-3 && abs(last.1 + 0.25) < 1e-3, "\(style): \(last)")
        }
    }

    @Test func mixesEveryStyleAcrossPacketsAsInOne() {
        // Interleaved as Windows writes them, so the channels differ
        let tail = split((0..<9_600).map { sin(Float($0) * 0.01) })
        let new = split((0..<9_600).map { cos(Float($0) * 0.03) })
        for style in styles {
            let run = { (piece: Int) -> (left: [Float], right: [Float]) in
                let mixer = Automix.Mixer(frames: 4_800, style: style, rate: Fixtures.rate)
                var out: (left: [Float], right: [Float]) = ([], [])
                for at in stride(from: 0, to: 4_800, by: piece) {
                    let frames = at..<min(at + piece, 4_800)
                    let held = { (side: (left: [Float], right: [Float])) in StereoBuffer(Array(side.left[frames]), Array(side.right[frames])) }
                    let part = mixer.mixed(held(new), held(tail), at: at, gains: (1, 0.5))
                    out.left += part.left
                    out.right += part.right
                }
                return out
            }
            #expect(run(61) == run(4_800), "\(style)")
        }
    }

    @Test func sweepsTheOutgoingDownAsTheIncomingOpens() {
        // 4 kHz, which the outgoing's low-pass ends far under and the incoming's high-pass lets through from the start
        let tone = (0..<48_000).map { i -> Float in
            let phase: Float = tau * 4_000 * Float(i) / Float(Fixtures.rate)
            return sin(phase)
        }
        let silence = [Float](repeating: 0, count: 48_000)
        let sweep = { (new: [Float], old: [Float]) in
            Automix.Mixer(frames: 48_000, style: .sweep(skew: false), rate: Fixtures.rate).mixed(StereoBuffer(new), StereoBuffer(old)).left
        }
        let (old, new) = (sweep(silence, tone), sweep(tone, silence))
        var (oldLate, newLate): (Float, Float) = (0, 0)
        for i in 0..<48_000 {
            // As the mixer places the frame
            let t = Float(i) * (1 / Float(48_000))
            let (rise, fall) = Automix.equalPower(t)
            if t > 0.8 {
                oldLate = max(oldLate, abs(old[i]) / fall)
            }
            if t >= Automix.openBy {
                newLate = max(newLate, abs(new[i] - tone[i] * rise))
            }
        }
        #expect(oldLate < 0.01, "the outgoing at \(oldLate)")
        #expect(newLate == 0, "the incoming whole once open")
    }

    @Test func echoesTheFirstBeatAndRingsOutByTheEnd() {
        let beat = 4_800
        // A tone throughout, which only the first beat should carry on
        let tone = (0..<4 * beat).map { i -> Float in
            let phase: Float = tau * 440 * Float(i) / Float(Fixtures.rate)
            return sin(phase) * 0.5
        }
        let mixer = Automix.Mixer(frames: 4 * beat, style: .echo(beat: beat), rate: Fixtures.rate)
        let heard = mixer.mixed(StereoBuffer(Array(repeating: 0, count: 4 * beat)), StereoBuffer(tone)).left
        let peak = { (beats: Range<Int>) in heard[(beats.lowerBound * beat)..<(beats.upperBound * beat)].map(abs).max() ?? 0 }
        // Past the seam, where the beat's tail still fades under the repeat
        let (second, third) = (heard[(beat + 960)..<(2 * beat)].map(abs).max() ?? 0, peak(2..<3))
        let closing = heard[(beat * 3 / 4)..<beat].map(abs).max() ?? 0
        #expect(closing > 0.45, "the first beat whole to its end, at \(closing)")
        let seam = heard[(beat + 192)..<(beat + 288)].map(abs).max() ?? 0
        #expect(seam > 0.2 && seam < 0.45, "crossfaded into the repeat with no gap, at \(seam)")
        #expect(second > 0.15 && second < 0.3, "the first echo one feedback down at \(second)")
        #expect(third < second * 0.6 && third > 0.05, "fed back at \(third)")
        let end = heard[(4 * beat - 48)...].map(abs).max() ?? 1
        #expect(end < 0.01, "rung out to \(end)")
    }

    @Test func ringsTheEchoOnOnceTheOutgoingEnds() {
        let beat = 4_800
        let tone = (0..<beat).map { sin(tau * 440 * Float($0) / Float(Fixtures.rate)) * 0.5 }
        let mixer = Automix.Mixer(frames: 4 * beat, style: .echo(beat: beat), rate: Fixtures.rate)
        let silence = { StereoBuffer(Array(repeating: 0, count: beat)) }
        _ = mixer.mixed(silence(), StereoBuffer(tone))
        let after = mixer.mixed(silence(), nil, at: beat).left.map(abs).max() ?? 0
        #expect(after > 0.15, "the first echo at \(after)")
    }

    @Test func mixesAtTheBuffersOffsetOnEachSidesRamp() {
        let (frames, offset) = (480, 100)
        let ones = StereoBuffer(Array(repeating: 1, count: frames))
        let out = StereoBuffer(Array(repeating: 0, count: offset + frames))
        // Ramps of the whole buffer, so a frame read from the blend's position rather than the offset shows
        let gains = (Crossfade.Ramp(from: 0, to: 1, length: offset + frames), Crossfade.Ramp(from: 1, to: 0.5, length: offset + frames))
        withExtendedLifetime(ones) {
            Automix.Mixer(frames: frames, style: .crossfade, rate: Fixtures.rate).mix(
                incoming: ones.channels, outgoing: ones.channels, gains: gains, count: frames, at: 0, into: out.output, offset: offset
            )
        }
        let left = out.samples.left
        #expect(left.prefix(offset).allSatisfy { $0 == 0 })
        let error = (0..<frames).map { frame in
            let fade = Automix.equalPower(Float(frame) / Float(frames))
            return abs(left[offset + frame] - fade.rise * gains.0.at(offset + frame) - fade.fall * gains.1.at(offset + frame))
        }
        #expect((error.max() ?? 1) < 1e-6)
    }
}
