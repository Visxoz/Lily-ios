import Accelerate
import Foundation
import Testing
@testable import YTMAudio

/// Rounded to nearest as Windows' is, where `Float.pi` rounds towards zero, so the signals match its sample for sample
private let tau = Float(2 * Double.pi)

/// Immutable post-metering snapshot; `Automix.Meter` holds value-only state and `analysis` is non-mutating.
struct Metered: @unchecked Sendable {
    let meter: Automix.Meter

    func analysis(
        frames: Int? = nil, seed: Automix.Beats? = nil, voice: Automix.Voice? = nil, tone: Automix.Tone? = nil
    ) -> Automix.Analysis {
        meter.analysis(frames: frames ?? meter.frames, seed: seed, voice: voice, tone: tone)
    }
}

/// Interleaved stereo `length` seconds long, as the Windows tests write their signals, each frame evaluated once for both channels
func stereo(_ length: Double, rate: Double = Fixtures.rate, _ at: (Int) -> Float) -> [Float] {
    let frames = Int(length * rate)
    var samples = [Float](repeating: 0, count: frames * 2)
    Fixtures.each(0..<frames) { frame in
        let value = at(frame)
        let index = frame * 2
        samples[index] = value
        samples[index + 1] = value
    }
    return samples
}

/// Interleaved stereo a channel each
private func split(_ samples: [Float]) -> (left: [Float], right: [Float]) {
    let frames = samples.count / 2
    var left = [Float](repeating: 0, count: frames)
    var right = [Float](repeating: 0, count: frames)
    Fixtures.each(0..<frames) { frame in
        let index = frame * 2
        left[frame] = samples[index]
        right[frame] = samples[index + 1]
    }
    return (left, right)
}

/// Interleaved stereo measured `piece` frames at a time, ready for repeated analyses without re-filtering
func metered(_ samples: [Float], rate: Double = Fixtures.rate, piece: Int = .max) -> Metered {
    let frames = samples.count / 2
    var mono = [Float](repeating: 0, count: frames)
    if frames > 0 {
        samples.withUnsafeBufferPointer { src in
            mono.withUnsafeMutableBufferPointer { dst in
                guard let base = src.baseAddress, let out = dst.baseAddress else { return }
                // Strided vDSP average matches `Crossfade.mono` without splitting or copying into a StereoBuffer
                var half: Float = 0.5
                vDSP_vasm(base, 2, base + 1, 2, &half, out, 1, vDSP_Length(frames))
            }
        }
    }
    var meter = Automix.Meter(rate: rate, frames: frames)
    Fixtures.feed(mono, piece: piece) { meter.add(mono: $0, count: $1) }
    return Metered(meter: meter)
}

/// Interleaved stereo measured `piece` frames at a time, as the engine feeds it, and analysed up to `frames`, the
/// beat model's `seed` taken as it is
func analysed(
    _ samples: [Float], rate: Double = Fixtures.rate, piece: Int = .max, frames: Int? = nil, seed: Automix.Beats? = nil,
    voice: Automix.Voice? = nil, tone: Automix.Tone? = nil
) -> Automix.Analysis {
    metered(samples, rate: rate, piece: piece).analysis(frames: frames, seed: seed, voice: voice, tone: tone)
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

/// The blend on one clock `plan` takes, if any, the keys heard as it hears them
func synced(_ tail: Automix.Analysis, _ intro: Automix.Analysis, voices: Automix.Voices = Automix.Voices()) -> Automix.Synced? {
    let heard = Automix.harmony(out: tail.tone?.key, next: intro.tone?.key)
    return Automix.synced(tail: tail, intro: intro, rate: Fixtures.rate, room: .max, voices: voices, heard: heard)
}

/// Bars of lead-in, ramp and settle, comparable
func sizes(_ layout: Automix.Layout) -> [Int] {
    [layout.lead, layout.ramp, layout.settle]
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
    let frames = Int(length * Fixtures.rate)
    var samples = [Float](repeating: 0, count: frames * 2)
    var rng = Fixtures.WhiteNoise(seed: 1)
    Fixtures.each(0..<frames) { frame in
        let factor = gain(Double(frame) / Fixtures.rate)
        let left = rng.next() * factor
        let right = rng.next() * factor
        let index = frame * 2
        samples[index] = left
        samples[index + 1] = right
    }
    return samples
}

/// `samples` scaled by `gain(t)`, `t` in seconds
func shaped(_ samples: [Float], _ gain: (Double) -> Float) -> [Float] {
    let frames = samples.count / 2
    var out = [Float](repeating: 0, count: samples.count)
    Fixtures.each(0..<frames) { frame in
        let factor = gain(Double(frame) / Fixtures.rate)
        let index = frame * 2
        out[index] = samples[index] * factor
        out[index + 1] = samples[index + 1] * factor
    }
    return out
}

/// `samples` silenced outside `range`, in seconds
func gated(_ samples: [Float], _ range: Range<Double>) -> [Float] {
    let frames = samples.count / 2
    var out = [Float](repeating: 0, count: samples.count)
    guard !range.isEmpty, frames > 0 else { return out }
    var start = max(0, min(frames, Int((range.lowerBound * Fixtures.rate).rounded(.up))))
    var end = max(start, min(frames, Int((range.upperBound * Fixtures.rate).rounded(.up))))
    // Match `range.contains(Double(frame) / Fixtures.rate)` exactly at the boundaries before bulk-copying
    while start > 0 && range.contains(Double(start - 1) / Fixtures.rate) { start -= 1 }
    while start < frames && !range.contains(Double(start) / Fixtures.rate) { start += 1 }
    while end > start && !range.contains(Double(end - 1) / Fixtures.rate) { end -= 1 }
    while end < frames && range.contains(Double(end) / Fixtures.rate) { end += 1 }
    if start < end {
        out.replaceSubrange((start * 2)..<(end * 2), with: samples[(start * 2)..<(end * 2)])
    }
    return out
}

func mixed(_ parts: [[Float]]) -> [Float] {
    guard let first = parts.first else { return [] }
    var out = first
    let count = vDSP_Length(out.count)
    guard count > 0 else { return out }
    for part in parts.dropFirst() {
        part.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                vDSP_vadd(d, 1, s, 1, d, 1, count)
            }
        }
    }
    return out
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

/// `gain` asked once a beat rather than at every frame of it
private func perBeat(_ gain: @escaping (Int) -> Float) -> (Int) -> Float {
    var (beat, level) = (-1, Float(0))
    return { next in
        if next != beat { (beat, level) = (next, gain(next)) }
        return level
    }
}

/// A kick at `bpm` from 0.13 s, the `k`th at `gain(k)`, a falling 60 Hz thump over 150 ms
func kicks(_ bpm: Double, _ length: Double, _ gain: @escaping (Int) -> Float) -> [Float] {
    let frames = Int(length * Fixtures.rate)
    var samples = [Float](repeating: 0, count: frames * 2)
    let period = 60 / bpm
    let gainAt = perBeat(gain)
    let firstFrame = max(0, min(frames, Int((0.13 * Fixtures.rate).rounded(.down))))
    Fixtures.each(firstFrame..<frames) { frame in
        let t = Double(frame) / Fixtures.rate - 0.13
        guard t >= 0 else { return }
        let level = gainAt(Int(t / period))
        guard level != 0 else { return }
        let since = Float(euclid(t, period))
        let decay: Float = exp(-since / 0.05)
        let phase: Float = tau * 60 * since
        let value = level * decay * sin(phase)
        let index = frame * 2
        samples[index] = value
        samples[index + 1] = value
    }
    return samples
}

/// Hats or snares, noise bursts fading over 30 ms, `count` to a beat at `bpm` from 0.13 s, the `k`th at `gain(k)`
func taps(_ bpm: Double, _ count: Double, _ length: Double, _ gain: @escaping (Int) -> Float) -> [Float] {
    let frames = Int(length * Fixtures.rate)
    var samples = [Float](repeating: 0, count: frames * 2)
    let step = 60 / bpm / count
    let gainAt = perBeat(gain)
    var rng = Fixtures.WhiteNoise(seed: 7)
    Fixtures.each(0..<frames) { frame in
        let left = rng.next()
        let right = rng.next()
        let t = Double(frame) / Fixtures.rate - 0.13
        guard t >= 0 else { return }
        let level = gainAt(Int(t / step))
        guard level != 0 else { return }
        let scale = level * exp(-Float(euclid(t, step)) / 0.03)
        let index = frame * 2
        samples[index] = scale * left
        samples[index + 1] = scale * right
    }
    return samples
}

/// Kicks as `kicks` plays them over a little noise, each bar's `phase`th beat of four accented
func accented(_ bpm: Double, _ length: Double, _ phase: Int) -> [Float] {
    mixed([kicks(bpm, length) { $0 % 4 == phase ? 0.6 : 0.25 }, noise(length) { _ in 0.05 }])
}

/// Cached 12 s loud intro shared across `blendSeconds` checks
private let loudShortIntro = analysed(noise(12) { _ in 1 })

/// The blend, in seconds, from `tail` into a steady loud intro
func blendSeconds(_ tail: [Float]) -> Double {
    seconds(Double(plan(analysed(tail), loudShortIntro).frames))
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

/// Bars of 2.5 s, every other 12 dB down
func bars(_ t: Double) -> Float {
    Int(t / 2.5).isMultiple(of: 2) ? 1 : 0.25
}

/// The outgoing item's last lyric line ending `last` seconds before its end, and the incoming's first word `first` seconds in
func voices(_ last: Double, _ first: Double) -> Automix.Voices {
    Automix.Voices(last: last * Fixtures.rate, first: first * Fixtures.rate, timed: true)
}

private let styles: [Automix.Style] = [
    .crossfade, .blend(trade: nil), .blend(trade: (2_000, 500)), .sweep(skew: false), .sweep(skew: true), .echo(beat: 1_100), .skip(beat: 1_100),
    .fade(.linear), .fade(.smooth), .drop(at: 1_200, rise: 600), .drop(at: 0, rise: 0),
]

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
            Fixtures.each(0..<24_000) { i in
                let since = Float(i / 2)
                let decay: Float = exp(-since / 4_800)
                let phase: Float = tau * 110 * since / Float(Fixtures.rate)
                samples[from + i] += 0.8 * decay * sin(phase)
            }
        }
        #expect(analysed(samples).beats == nil)
    }

    @Test func meetsANearTempoOnOneClock() throws {
        let tail = analysed(clicks(120, from: 0.21, for: 34))
        for bpm in [117.0, 124] {
            let found = try #require(synced(tail, analysed(clicks(bpm, from: 0.05, for: 30))), "\(bpm)")
            let (clock, decks) = try #require(found.stretched, "\(bpm)")
            // The incoming at the outgoing's tempo, the outgoing at the incoming's by the end
            let speed = { (deck: Stretch, at: Double) in deck.songFrames(at + 1) - deck.songFrames(at) }
            #expect(abs(speed(decks.incoming, 0) - 120 / bpm) < 0.002, "\(bpm)")
            #expect(abs(speed(decks.outgoing, clock.frames - 1) - bpm / 120) < 0.002, "\(bpm)")
            // The incoming's first click heard on an outgoing click, the blend ending on another
            let heard = { (frame: Double) in seconds(Double(found.start) + decks.outgoing.songFrames(frame)) }
            #expect(offGrid(heard(decks.incoming.playedFrames(0.05 * Fixtures.rate)), 0.21, 0.5) < 0.004, "\(bpm)")
            #expect(offGrid(heard(clock.frames), 0.21, 0.5) < 0.012, "\(bpm)")
        }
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
        #expect(read.longest(rate: Fixtures.rate) == (5.2 + Automix.sungSlackSeconds) * Fixtures.rate, "slack for the line held past its singing")
        let none = voices(Sung(), unknown, unknown)
        #expect(read.known && !none.known)
        #expect(none.longest(rate: Fixtures.rate) == nil)
        // A 10 s tail heard `by` seconds earlier and the intro as it is, so the lyrics' last word ends at 6 less `by`
        let earlier = { (by: Double) in { (frame: Double) in frame - by * Fixtures.rate } }
        let apart = { (voices: Automix.Voices, by: Double) in
            voices.apart(tail: 10 * Fixtures.rate, out: earlier(by), into: earlier(0), rate: Fixtures.rate)
        }
        #expect(apart(read, 3.4), "within the slack")
        #expect(!apart(read, 3.2), "past it")
        #expect(apart(none, 10), "unknown")
        let noWords = voices(Sung(current: [], next: [0.2..<0.5]), unknown, unknown)
        #expect(noWords.last == nil && noWords.first == nil, "no words left")
        let fromSound = voices(Sung(), sungOver, sungOver)
        #expect(fromSound.last == Fixtures.rate && fromSound.first == 0.5 * Fixtures.rate, "the voice heard where there are no lyrics")
        #expect(fromSound.longest(rate: Fixtures.rate) == 1.5 * Fixtures.rate, "no slack, as heard windows bound the singing")
        #expect(!apart(fromSound, 3.4), "no slack without lyrics")
        let clear = voices(Sung(current: [], next: [0.2..<0.5]), unsung, unsung)
        #expect(clear.last == 3 * Fixtures.rate && clear.first == 3 * Fixtures.rate, "no voice heard in either window")
    }

    /// Mono sine wave at `hz` over `frames`, shifted by `phase` radians and scaled by `amplitude`
    func tone(_ hz: Float, frames: Int, rate: Double = Fixtures.rate, phase: Float = 0, amplitude: Float = 1) -> [Float] {
        var out = [Float](repeating: 0, count: frames)
        let rateFloat = Float(rate)
        Fixtures.each(0..<frames) { i in
            out[i] = sin(tau * hz * Float(i) / rateFloat + phase) * amplitude
        }
        return out
    }

    @Test(arguments: [44_100.0, 48_000.0, 44_137.0])
    func copiedMetersKeepIndependentBands(rate: Double) {
        let frames = Int(rate)
        var first = Automix.Meter(rate: rate, frames: frames)
        var second = first
        Fixtures.feed(tone(55, frames: frames, rate: rate), piece: 997) { first.add(mono: $0, count: $1) }
        Fixtures.feed(tone(4_000, frames: frames, rate: rate), piece: 997) { second.add(mono: $0, count: $1) }
        #expect(Metered(meter: first).analysis().bass)
        #expect(!Metered(meter: second).analysis().bass)
    }

    /// RMS amplitude scaled to sine peak over one cycle centred on `centre`, divided by the fade curve
    func envelope(_ samples: [Float], hz: Float, at centre: Int, gain: (Int) -> Float) -> Float {
        let width = max(Int(Fixtures.rate / Double(hz)), 48)
        let start = max(centre - width / 2, 0)
        let end = min(start + width, samples.count)
        var sum = 0.0
        Fixtures.each(start..<end) { i in
            let scaled = Double(samples[i]) / Double(gain(i))
            sum += scaled * scaled
        }
        return Float((2 * sum / Double(end - start)).squareRoot())
    }

    /// Left channel mixed from mono `incoming` and `outgoing` under `style`
    func mixedLeft(_ incoming: [Float], _ outgoing: [Float], style: Automix.Style, rate: Double = Fixtures.rate) -> [Float] {
        Automix.Mixer(frames: incoming.count, style: style, rate: rate)
            .mixed(StereoBuffer(incoming), StereoBuffer(outgoing)).left
    }

    @Test func tradesTheBassRatherThanSummingIt() {
        let peak = mixedLeft(
            tone(50, frames: 48_000, phase: 0.3), tone(50, frames: 48_000), style: .blend(trade: (24_000, 4_800))
        ).map(abs).max() ?? 0
        // Equal-power curves alone would sum the two near 1.4
        #expect(peak < 1.05, "peaked at \(peak)")
    }

    @Test func keepsSubBassAndUpperBassBalancedThroughTrade() {
        // Fixed-160 Hz cascaded Butterworth low-shelf avoids both the 30 Hz sub-bass hole and 100 Hz upper-bass doubling
        let (frames, tradeAt, tradeLength) = (48_000, 16_000, 16_000)
        let silence = [Float](repeating: 0, count: frames)
        let style = Automix.Style.blend(trade: (tradeAt, tradeLength))
        for hz: Float in [30, 50, 100] {
            let signal = tone(hz, frames: frames)
            let incoming = mixedLeft(signal, silence, style: style)
            let outgoing = mixedLeft(silence, signal, style: style)
            let mid = tradeAt + tradeLength / 2
            let inMid = envelope(incoming, hz: hz, at: mid) { Automix.equalPower(Float($0) / Float(frames)).rise }
            let outMid = envelope(outgoing, hz: hz, at: mid) { Automix.equalPower(Float($0) / Float(frames)).fall }
            let uncorrelated = (0.5 * (inMid * inMid + outMid * outMid)).squareRoot()
            #expect(uncorrelated > 0.65 && uncorrelated < 0.80, "\(hz) Hz mid balance: in=\(inMid), out=\(outMid)")
            // Verify monotonic completion past 90 percent with no dry-tail dip at 30 Hz
            let nearEnd = envelope(incoming, hz: hz, at: tradeAt + tradeLength * 19 / 20) {
                Automix.equalPower(Float($0) / Float(frames)).rise
            }
            #expect(nearEnd > inMid && nearEnd > 0.90, "\(hz) Hz near-end dip: \(nearEnd) vs \(inMid)")
        }
    }

    @Test func keepsTheBassWholeOnTheDeckHoldingIt() {
        // The outgoing's lows hold full up to the swap and the incoming's after it, while the mids just fade
        let (frames, tradeAt, tradeLength) = (48_000, 26_000, 2_400)
        let silence = [Float](repeating: 0, count: frames)
        let style = Automix.Style.blend(trade: (tradeAt, tradeLength))
        let fade = { (i: Int) in Automix.equalPower(Float(i) / Float(frames)) }
        let outLow = mixedLeft(silence, tone(40, frames: frames), style: style)
        let inLow = mixedLeft(tone(40, frames: frames), silence, style: style)
        let outMid = mixedLeft(silence, tone(2_000, frames: frames), style: style)
        for at in [6_000, 16_000, 24_000] {
            let level = envelope(outLow, hz: 40, at: at) { _ in 1 }
            #expect(abs(level - 1) < 0.05, "outgoing lows at \(at): \(level)")
            let mid = envelope(outMid, hz: 2_000, at: at) { fade($0).fall }
            #expect(abs(mid - 1) < 0.02, "outgoing mids at \(at) left alone: \(mid)")
        }
        for at in [30_000, 40_000, 47_000] {
            let level = envelope(inLow, hz: 40, at: at) { _ in 1 }
            #expect(abs(level - 1) < 0.05, "incoming lows at \(at): \(level)")
        }
        // In-phase lows on both decks hold at one through the swap itself
        let both = mixedLeft(tone(40, frames: frames), tone(40, frames: frames), style: style)
        let swap = envelope(both, hz: 40, at: tradeAt + tradeLength / 4) { _ in 1 }
        #expect(abs(swap - 1) < 0.05, "in-phase lows mid-swap: \(swap)")
    }

    @Test func tradesBassWithoutAPhaseCancellationNotch() {
        let (frames, tradeAt, tradeLength) = (48_000, 16_000, 16_000)
        let silence = [Float](repeating: 0, count: frames)
        let style = Automix.Style.blend(trade: (tradeAt, tradeLength))
        // Covers raw and eased 1/3, 1/2, 2/3 where LR4 dry-wet mixes cancel to zero
        let probes: [Double] = [1.0 / 3, 0.387, 0.5, 0.613, 2.0 / 3]
        for hz: Float in [80, 120, 160, 200, 250] {
            let signal = tone(hz, frames: frames)
            let incoming = mixedLeft(signal, silence, style: style)
            let outgoing = mixedLeft(silence, signal, style: style)
            let inLevels = probes.map { u in
                envelope(incoming, hz: hz, at: tradeAt + Int(Double(tradeLength) * u)) {
                    Automix.equalPower(Float($0) / Float(frames)).rise
                }
            }
            let outLevels = probes.map { u in
                envelope(outgoing, hz: hz, at: tradeAt + Int(Double(tradeLength) * u)) {
                    Automix.equalPower(Float($0) / Float(frames)).fall
                }
            }
            // Corner and above must stay well above zero, where LR4 dry-wet hit zero at 160 Hz, and move monotonically
            let floor: Float = hz >= 160 ? 0.65 : hz >= 120 ? 0.30 : 0.05
            #expect(inLevels.allSatisfy { $0 > floor }, "incoming \(hz) Hz notched: \(inLevels)")
            #expect(outLevels.allSatisfy { $0 > floor }, "outgoing \(hz) Hz notched: \(outLevels)")
            #expect(zip(inLevels, inLevels.dropFirst()).allSatisfy { $1 >= $0 - 0.02 }, "incoming \(hz) Hz dipped: \(inLevels)")
            #expect(zip(outLevels, outLevels.dropFirst()).allSatisfy { $1 <= $0 + 0.02 }, "outgoing \(hz) Hz bumped: \(outLevels)")
        }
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
        let tail = split(Fixtures.wave(9_600) { sin(Float($0) * 0.01) })
        let new = split(Fixtures.wave(9_600) { cos(Float($0) * 0.03) })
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
        let signal = tone(4_000, frames: 48_000)
        let silence = [Float](repeating: 0, count: 48_000)
        let (old, new) = (
            mixedLeft(silence, signal, style: .sweep(skew: false)),
            mixedLeft(signal, silence, style: .sweep(skew: false))
        )
        var (oldLate, newLate): (Float, Float) = (0, 0)
        Fixtures.each(0..<48_000) { i in
            // As the mixer places the frame
            let t = Float(i) * (1 / Float(48_000))
            let (rise, fall) = Automix.equalPower(t)
            if t > 0.8 {
                oldLate = max(oldLate, abs(old[i]) / fall)
            }
            if t >= Automix.openBy {
                newLate = max(newLate, abs(new[i] - signal[i] * rise))
            }
        }
        #expect(oldLate < 0.01, "the outgoing at \(oldLate)")
        #expect(newLate == 0, "the incoming whole once open")
    }

    @Test(arguments: [48_000.0, 96_000.0])
    func sweepsWithoutAStartupClickAtHighRates(rate: Double) {
        let frames = Int(rate)
        // Cosine starts at full scale on frame 0 where a cold low-pass otherwise drops sharply
        let signal = tone(100, frames: frames, rate: rate, phase: Float.pi / 2)
        let silence = [Float](repeating: 0, count: frames)
        let out = mixedLeft(silence, signal, style: .sweep(skew: false), rate: rate)
        #expect(abs(out[0] - signal[0]) < 1e-6, "frame 0 starts dry at \(rate) Hz")
        let maxStep = zip(out.prefix(256), out.prefix(256).dropFirst()).map { abs($1 - $0) }.max() ?? 1
        #expect(maxStep < 0.05, "smooth entry ramp at \(rate) Hz, max step \(maxStep)")
    }

    @Test func sweepsWithoutAPhaseCancellationNotch() {
        let frames = 48_000
        let silence = [Float](repeating: 0, count: frames)
        let inPoints: [Double] = [0.1, 0.2, 0.3, 0.4, 0.5, 0.56, 0.65]
        let outPoints: [Double] = [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9]
        for hz: Float in [80, 160, 400, 1_000, 4_000] {
            let signal = tone(hz, frames: frames)
            let incoming = mixedLeft(signal, silence, style: .sweep(skew: false))
            let outgoing = mixedLeft(silence, signal, style: .sweep(skew: false))
            let inLevels = inPoints.map { p in
                envelope(incoming, hz: hz, at: Int(Double(frames) * p)) { Automix.equalPower(Float($0) / Float(frames)).rise }
            }
            let outLevels = outPoints.map { p in
                envelope(outgoing, hz: hz, at: Int(Double(frames) * p)) { Automix.equalPower(Float($0) / Float(frames)).fall }
            }
            #expect(zip(inLevels, inLevels.dropFirst()).allSatisfy { $1 >= $0 - 0.03 }, "incoming \(hz) Hz dipped: \(inLevels)")
            #expect(zip(outLevels, outLevels.dropFirst()).allSatisfy { $1 <= $0 + 0.03 }, "outgoing \(hz) Hz bumped: \(outLevels)")
            #expect((inLevels.last ?? 0) > 0.99 && (outLevels.first ?? 0) > 0.95, "\(hz) Hz endpoints")
        }
    }

    @Test func skewedSweepFiltersDuringAudibleOverlap() {
        let frames = 48_000
        let silence = [Float](repeating: 0, count: frames)
        let skewFade = { (i: Int) in Automix.equalPower((Float(i) / Float(frames) - 0.4) / 0.2) }
        let lowTone = tone(100, frames: frames)
        let incoming = mixedLeft(lowTone, silence, style: .sweep(skew: true))
        // Silent before the overlap starts at 0.4, high-pass filtered across 0.4 to 0.6, dry once open
        #expect(incoming.prefix(19_190).allSatisfy { $0 == 0 }, "muted before overlap")
        let earlyIn = envelope(incoming, hz: 100, at: Int(Double(frames) * 0.45)) { skewFade($0).rise }
        let lateIn = envelope(incoming, hz: 100, at: Int(Double(frames) * 0.55)) { skewFade($0).rise }
        let openIn = envelope(incoming, hz: 100, at: Int(Double(frames) * 0.80)) { skewFade($0).rise }
        #expect(earlyIn < 0.15 && lateIn > earlyIn && lateIn < 0.5, "attenuated during overlap: \(earlyIn), \(lateIn)")
        #expect(openIn > 0.99, "open past 0.76: \(openIn)")
        let midTone = tone(600, frames: frames)
        let highTone = tone(4_000, frames: frames)
        let outgoingMid = mixedLeft(silence, midTone, style: .sweep(skew: true))
        let outgoingHigh = mixedLeft(silence, highTone, style: .sweep(skew: true))
        let midAtEnd = envelope(outgoingMid, hz: 600, at: Int(Double(frames) * 0.55)) { skewFade($0).fall }
        let highMid = envelope(outgoingHigh, hz: 4_000, at: Int(Double(frames) * 0.50)) { skewFade($0).fall }
        #expect(midAtEnd < 0.4, "low-pass swept near 300 Hz by 0.6, 600 Hz at \(midAtEnd)")
        #expect(highMid < 0.01, "4 kHz rolled off by 0.5, at \(highMid)")
        #expect(outgoingMid.dropFirst(28_810).allSatisfy { $0 == 0 }, "silent past 0.6")
    }

    @Test func ducksIncomingBassDuringTheFirstEchoBeat() {
        let beat = 12_000
        let frames = 4 * beat
        let kick = tone(60, frames: frames)
        let silence = [Float](repeating: 0, count: frames)
        let incoming = mixedLeft(kick, silence, style: .echo(beat: beat))
        let duringBeat = envelope(incoming, hz: 60, at: beat * 3 / 4) {
            Automix.equalPower(Float($0) / Float(beat)).rise
        }
        let afterOpen = envelope(incoming, hz: 60, at: beat * 2) { _ in 1 }
        #expect(duringBeat < 0.25, "bass ducked during beat 1 at \(duringBeat)")
        #expect(afterOpen > 0.99, "bass open after beat 1.5 at \(afterOpen)")
    }

    @Test(arguments: [16_971, 24_000, 33_941])
    func crossesASkipOverAsFastAsACrossfadeThenEchoes(beat: Int) {
        let frames = 4 * beat
        let silence = [Float](repeating: 0, count: frames)
        // Its bass comes in with the rest, whole by a crossfade's end or the beat's
        let across = min(beat, Int(PlaybackEngine.skipBlendSeconds * Fixtures.rate))
        let incoming = mixedLeft(tone(60, frames: frames), silence, style: .skip(beat: beat))
        #expect(envelope(incoming, hz: 60, at: across / 2) { Automix.equalPower(Float($0) / Float(across)).rise } > 0.99)
        #expect(envelope(incoming, hz: 60, at: across + 800) { _ in 1 } > 0.99, "whole from there on")
        // The outgoing falls away as fast, though its first echo is of the whole beat
        let outgoing = mixedLeft(silence, tone(440, frames: frames), style: .skip(beat: beat))
        #expect(envelope(outgoing, hz: 440, at: across / 2) { Automix.equalPower(Float($0) / Float(across)).fall } > 0.99)
        #expect(outgoing[across..<beat].allSatisfy { $0.magnitude < 1e-6 }, "gone until it echoes")
        #expect(outgoing[(2 * beat - 2_000)..<(2 * beat)].map(abs).max() ?? 0 > 0.3, "the beat's end echoed though it was never heard")
    }

    @Test func echoesTheFirstBeatAndRingsOutByTheEnd() {
        let beat = 4_800
        // A tone throughout, which only the first beat should carry on
        let signal = tone(440, frames: 4 * beat, amplitude: 0.5)
        let mixer = Automix.Mixer(frames: 4 * beat, style: .echo(beat: beat), rate: Fixtures.rate)
        let heard = mixer.mixed(StereoBuffer(Array(repeating: 0, count: 4 * beat)), StereoBuffer(signal)).left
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
        let signal = tone(440, frames: beat, amplitude: 0.5)
        let mixer = Automix.Mixer(frames: 4 * beat, style: .echo(beat: beat), rate: Fixtures.rate)
        let silence = { StereoBuffer(Array(repeating: 0, count: beat)) }
        _ = mixer.mixed(silence(), StereoBuffer(signal))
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
