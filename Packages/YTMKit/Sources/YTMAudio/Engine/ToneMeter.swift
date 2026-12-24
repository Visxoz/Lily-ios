import Accelerate
import os

extension Automix {
    /// Tonal evidence of a window rather than its key, so profiles and thresholds can change without old analyses going stale
    struct Tone: Codable, Equatable, Sendable {
        /// Twelve pitch classes from C, the strongest 1
        let chroma: [Float]
        /// Tuning off concert pitch, from minus 50 up to 50
        let cents: Float

        /// Krumhansl key profiles, tonic first
        static let major: [Float] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
        static let minor: [Float] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]
        private static let shapes = [unit(major), unit(minor)]
        /// The best key must beat the best on another wheel number by this much correlation
        private static let margin: Float = 0.05
        /// The least correlation a key must reach, so weak profiles never pass on a lucky margin
        private static let minCorrelation: Float = 0.45
        /// The least spread of the chroma over its mean, as noise and applause reach 0.2 and keyed music starts at 0.24
        private static let flatness: Float = 0.22

        typealias Key = (tonic: Int, minor: Bool, confident: Bool, cents: Float)

        /// The best of the 24 keys by correlation with the profiles, with the tuning, nil for a malformed chroma
        var key: Key? {
            guard chroma.count == 12 else { return nil }
            // Correlation ignores how flat the chroma is, so noise would still find a key
            var sum: Float = 0
            for c in chroma { sum += c }
            let mean = sum / 12
            return withUnsafeTemporaryAllocation(of: Float.self, capacity: 36) { buf in
                guard let x = buf.baseAddress else { return nil }
                let r = x + 12
                var sumSq: Float = 0
                for i in 0..<12 {
                    let d = chroma[i] - mean
                    x[i] = d
                    sumSq += d * d
                }
                let spread = (sumSq / 12).squareRoot()
                let length = sumSq.squareRoot()
                if length > 0 {
                    let inv = 1 / length
                    for i in 0..<12 { x[i] *= inv }
                }
                var found = 0
                var bestScore: Float = -.infinity
                for index in 0..<24 {
                    let (shape, tonic) = (Self.shapes[index / 12], index % 12)
                    var dot: Float = 0
                    for i in 0..<12 {
                        let k = i >= tonic ? i - tonic : i - tonic + 12
                        dot += x[i] * shape[k]
                    }
                    r[index] = dot
                    if dot > bestScore { (found, bestScore) = (index, dot) }
                }
                let wheel = Self.camelot(found % 12, minor: found >= 12)
                // A relative major or minor shares the notes, so it says nothing against the key
                var second: Float = -.infinity
                for index in 0..<24 where Self.camelot(index % 12, minor: index >= 12) != wheel {
                    if r[index] > second { second = r[index] }
                }
                let confident = bestScore >= Self.minCorrelation && bestScore - second >= Self.margin && spread > Self.flatness * mean
                return (found % 12, found >= 12, confident, cents)
            }
        }

        /// Its number on the Camelot wheel, each fifth one step round, a minor key numbered as its relative major
        fileprivate static func camelot(_ tonic: Int, minor: Bool) -> Int {
            (tonic % 12 + 12 + (minor ? 3 : 0)) * 7 % 12
        }

        /// Centred to unit length, so a dot product is the Pearson correlation
        private static func unit(_ v: [Float]) -> [Float] {
            let mean = v.reduce(0, +) / Float(v.count)
            let centred = v.map { $0 - mean }
            let length = centred.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return length > 0 ? centred.map { $0 / length } : centred
        }
    }

    enum Harmony {
        case unknown
        case agree
        case apart
        case detuned
    }

    /// The most cents two tunings may sit off a whole semitone, 25 heard plus the estimate's own spread
    private static let maxDetune = 35.0

    /// For two confident keys, detuned where their tunings sit over `maxDetune` off a whole semitone apart, else agree
    /// within one step of it on the Camelot wheel, major or minor, apart further
    static func harmony(out: Tone.Key?, next: Tone.Key?) -> Harmony {
        guard let out, let next, out.confident, next.confident else { return .unknown }
        let shift = (Double(out.cents) - Double(next.cents)) / 100
        // A kept tuning out of range, or not a number, would trap the conversion below
        guard abs(shift) < 100 else { return .unknown }
        let semitones = shift.rounded()
        guard abs(shift - semitones) * 100 <= maxDetune else { return .detuned }
        let steps = abs(Tone.camelot(out.tonic + Int(semitones), minor: out.minor) - Tone.camelot(next.tonic, minor: next.minor))
        // Major or minor is misheard within one song too often to count, the wheel number holds.
        return min(steps, 12 - steps) <= 1 ? .agree : .apart
    }
}

/// Spectral peaks from 50 Hz to 3 kHz folded into pitch classes a cent wide, at the decode rate
final class ToneMeter {
    /// Immutable FFT setup and split Hann windows cached lazily per size so repeated windows never rebuild them
    private struct SharedPlan: @unchecked Sendable {
        let fft: FFTSetup
        let evenWindow: [Float]
        let oddWindow: [Float]
    }

    private static let bins = 1_200
    private static let plans = OSAllocatedUnfairLock<[vDSP_Length: SharedPlan]>(initialState: [:])
    private static let centTurns: [(cos: Float, sin: Float)] = (0..<100).map { c in
        let turn = 2 * Float.pi * Float(c) / 100
        return (cos(turn), sin(turn))
    }

    private let length: Int
    private let log2n: vDSP_Length
    private let fft: FFTSetup
    private let evenWindow: [Float]
    private let oddWindow: [Float]
    private let low: Int
    private let high: Int
    /// A peak at FFT bin k falls in pitch bin 1200 log2 k plus this
    private let offset: Float
    private let storage: UnsafeMutablePointer<Float>
    /// Mono ping-pong halves, alternating so hops never copy the trailing half back to the front
    private let samples: UnsafeMutablePointer<Float>
    private let real: UnsafeMutablePointer<Float>
    private let imaginary: UnsafeMutablePointer<Float>
    private let frameBins: UnsafeMutablePointer<Float>
    private let total: UnsafeMutablePointer<Float>
    private var writeHalf = 0
    private var primed = false
    private var filled = 0

    init?(rate: Double) {
        guard rate.isFinite, rate >= 1_000 else { return nil }
        // Bins at most 3 Hz apart as the key estimate was tuned at, 6 Hz lost confidence, capped against a bogus rate
        let log2n = vDSP_Length(min(max(14, log2(rate / 3).rounded(.up)), 17))
        let length = 1 << Int(log2n)
        let (low, high) = (max(Int(50 * Double(length) / rate), 2), min(Int(3_000 * Double(length) / rate), length / 2 - 2))
        guard low < high, let plan = Self.sharedPlan(log2n: log2n, length: length) else { return nil }
        (self.log2n, self.length, self.fft, self.low, self.high) = (log2n, length, plan.fft, low, high)
        (evenWindow, oddWindow) = (plan.evenWindow, plan.oddWindow)
        offset = Float(6_900 + 1_200 * log2(rate / Double(length) / 440))
        storage = .allocate(capacity: 2 * length + 2 * Self.bins)
        storage.initialize(repeating: 0, count: 2 * length + 2 * Self.bins)
        (samples, real) = (storage, storage + length)
        (imaginary, frameBins, total) = (real + length / 2, real + length, real + length + Self.bins)
    }

    deinit {
        storage.deallocate()
    }

    private static func sharedPlan(log2n: vDSP_Length, length: Int) -> SharedPlan? {
        plans.withLock { cache in
            if let existing = cache[log2n] { return existing }
            guard let fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
            // Hann over the length, so a full scale sine in both channels peaks at 1
            var window = [Float](repeating: 0, count: length)
            vDSP_hann_window(&window, vDSP_Length(length), Int32(vDSP_HANN_DENORM))
            var scale = Float(2) / Float(length)
            vDSP_vsmul(window, 1, &scale, &window, 1, vDSP_Length(length))
            let half = length / 2
            var even = [Float](repeating: 0, count: half)
            var odd = [Float](repeating: 0, count: half)
            for i in 0..<half {
                even[i] = window[2 * i]
                odd[i] = window[2 * i + 1]
            }
            let made = SharedPlan(fft: fft, evenWindow: even, oddWindow: odd)
            cache[log2n] = made
            return made
        }
    }

    /// Feeds pre-mixed mono samples so `Track.Meters` only downmixes each decoded chunk once
    func add(mono: UnsafePointer<Float>, count: Int) {
        let half = length / 2
        var done = 0
        while done < count {
            let run = min(count - done, half - filled)
            (samples + writeHalf * half + filled).update(from: mono + done, count: run)
            done += run
            filled += run
            guard filled == half else { continue }
            filled = 0
            if primed {
                transform(first: samples + (1 - writeHalf) * half, second: samples + writeHalf * half)
            } else {
                primed = true
            }
            writeHalf = 1 - writeHalf
        }
    }

    /// Nil when no frame had a peak
    func tone() -> Automix.Tone? {
        var loudest: Float = 0
        vDSP_maxv(total, 1, &loudest, vDSP_Length(Self.bins))
        guard loudest > 0, loudest.isFinite else { return nil }
        // Normalise by `loudest` up front so large finite peaks can never overflow `x`, `y` or `chroma` to NaN
        let invLoudest = 1 / loudest
        var (x, y): (Float, Float) = (0, 0)
        for c in 0..<100 {
            var folded: Float = 0
            for octave in 0..<12 { folded += total[octave * 100 + c] * invLoudest }
            let trig = Self.centTurns[c]
            (x, y) = (x + folded * trig.cos, y + folded * trig.sin)
        }
        let turn = atan2(y, x) / (2 * Float.pi)
        guard turn.isFinite else { return nil }
        let shift = turn >= 0.5 ? turn - 1 : turn
        var chroma = [Float](repeating: 0, count: 12)
        // Each cent's fractional offset repeats across all 12 octaves, so trig runs 100 times instead of 1,200
        for c in 0..<100 {
            let frac = Float(c) / 100 - shift
            let step = frac.rounded()
            let weight = cos(Float.pi * (frac - step))
            let scaled = weight * weight * invLoudest
            let baseClass = Int(step) + 12
            for octave in 0..<12 {
                chroma[(octave + baseClass) % 12] += scaled * total[octave * 100 + c]
            }
        }
        let strongest = chroma.max() ?? 0
        guard strongest.isFinite else { return nil }
        return Automix.Tone(chroma: strongest > 0 ? chroma.map { $0 / strongest } : chroma, cents: shift * 100)
    }

    /// The full frame onto the histogram, weighted by its peak so quiet tails barely sway the key
    private func transform(first: UnsafePointer<Float>, second: UnsafePointer<Float>) {
        let quarter = length / 4
        let count = vDSP_Length(quarter)
        // Windowed straight into split form, even samples real and odd imaginary, with stride-1 window reads
        evenWindow.withUnsafeBufferPointer { even in
            oddWindow.withUnsafeBufferPointer { odd in
                guard let e = even.baseAddress, let o = odd.baseAddress else { return }
                vDSP_vmul(first, 2, e, 1, real, 1, count)
                vDSP_vmul(second, 2, e + quarter, 1, real + quarter, 1, count)
                vDSP_vmul(first + 1, 2, o, 1, imaginary, 1, count)
                vDSP_vmul(second + 1, 2, o + quarter, 1, imaginary + quarter, 1, count)
            }
        }
        var split = DSPSplitComplex(realp: real, imagp: imaginary)
        vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
        // Only transform magnitudes across the 50 Hz to 3 kHz band read below
        var band = DSPSplitComplex(realp: real + low - 1, imagp: imaginary + low - 1)
        vDSP_zvabs(&band, 1, real + low - 1, 1, vDSP_Length(high - low + 3))
        var top: Float = 0
        vDSP_maxv(real + low, 1, &top, vDSP_Length(high - low + 1))
        // Silent as the sound end counts it, so what follows the end of a tail never votes
        guard top > Crossfade.silence, top.isFinite else { return }
        defer { vDSP_vclr(frameBins, 1, vDSP_Length(Self.bins)) }
        let quiet = top / 100
        for k in low...high {
            let m = real[k]
            guard m > quiet, m > real[k - 1], m >= real[k + 1] else { continue }
            let q = Automix.vertex(log(real[k - 1] + 1e-12), log(m), log(real[k + 1] + 1e-12))
            frameBins[(Int((1_200 * log2(Float(k) + q) + offset).rounded()) % Self.bins + Self.bins) % Self.bins] += m
        }
        var sum: Float = 0
        vDSP_sve(frameBins, 1, &sum, vDSP_Length(Self.bins))
        guard sum > 0, sum.isFinite else { return }
        var scale = top / sum
        vDSP_vsma(frameBins, 1, &scale, total, 1, total, 1, vDSP_Length(Self.bins))
    }
}

extension Automix.Tone {
    /// Drops broken or non-finite saved tone data before key matching reads it.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let chroma = try values.decode([Float].self, forKey: .chroma)
        let cents = try values.decode(Float.self, forKey: .cents)
        guard chroma.count == 12, chroma.allSatisfy({ $0.isFinite && $0 >= 0 }), cents.isFinite, abs(cents) <= 100 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Tone"))
        }
        self.init(chroma: chroma, cents: cents)
    }
}
