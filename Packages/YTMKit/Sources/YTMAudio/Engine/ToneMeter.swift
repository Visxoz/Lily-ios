import Accelerate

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
        private static let margin: Float = 0.08
        /// The least spread of the chroma over its mean, as noise and applause reach 0.2 and keyed music starts at 0.24
        private static let flatness: Float = 0.22

        typealias Key = (tonic: Int, minor: Bool, confident: Bool, cents: Float)
        private static let names = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]

        /// The best of the 24 keys by correlation with the profiles, with the tuning, nil for a malformed chroma
        var key: Key? {
            guard chroma.count == 12 else { return nil }
            // Correlation ignores how flat the chroma is, so noise would still find a key
            let mean = chroma.reduce(0, +) / 12
            let spread = (chroma.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / 12).squareRoot()
            let x = Self.unit(chroma)
            let r = (0..<24).map { index in
                let (shape, tonic) = (Self.shapes[index / 12], index % 12)
                return (0..<12).reduce(Float(0)) { $0 + x[$1] * shape[($1 - tonic + 12) % 12] }
            }
            let found = r.indices.max { r[$0] < r[$1] } ?? 0
            let wheel = Self.camelot(found % 12, minor: found >= 12)
            // A relative major or minor shares the notes, so it says nothing against the key
            let second = r.indices.lazy.filter { Self.camelot($0 % 12, minor: $0 >= 12) != wheel }.map { r[$0] }.max() ?? -.infinity
            return (found % 12, found >= 12, r[found] - second >= Self.margin && spread > Self.flatness * mean, cents)
        }

        /// The key as the log names it, an unsure one marked
        static func name(_ key: Key?) -> String {
            guard let key else { return "no key" }
            return names[key.tonic] + (key.minor ? "m" : "") + (key.confident ? "" : "?")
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

    /// For two confident keys, detuned where the outgoing's tuning at speed sits over `maxDetune` off the next's, else
    /// agree within one step of it on the Camelot wheel or its relative, apart further
    static func harmony(out: Tone.Key?, next: Tone.Key?, speed: Double) -> Harmony {
        guard let out, let next, out.confident, next.confident else { return .unknown }
        let shift = (Double(out.cents) + 1_200 * log2(speed) - Double(next.cents)) / 100
        // Also keeps a speed or tuning that is not a number from the conversion below
        guard abs(shift) < 100 else { return .unknown }
        let semitones = shift.rounded()
        guard abs(shift - semitones) * 100 <= maxDetune else { return .detuned }
        let steps = abs(Tone.camelot(out.tonic + Int(semitones), minor: out.minor) - Tone.camelot(next.tonic, minor: next.minor))
        return min(steps, 12 - steps) <= 1 ? .agree : .apart
    }
}

/// Spectral peaks from 50 Hz to 3 kHz folded into pitch classes a cent wide, at the decode rate
final class ToneMeter {
    private static let bins = 1_200
    private let length: Int
    private let log2n: vDSP_Length
    private let fft: FFTSetup
    private let low: Int
    private let high: Int
    /// A peak at FFT bin k falls in pitch bin 1200 log2 k plus this
    private let offset: Float
    private let storage: UnsafeMutablePointer<Float>
    private let window: UnsafeMutablePointer<Float>
    /// Mono, the second half of the last frame then what has come since
    private let samples: UnsafeMutablePointer<Float>
    private let real: UnsafeMutablePointer<Float>
    private let imaginary: UnsafeMutablePointer<Float>
    private let frameBins: UnsafeMutablePointer<Float>
    private let total: UnsafeMutablePointer<Float>
    private var filled = 0

    init?(rate: Double) {
        guard rate > 0 else { return nil }
        // Bins about 3 Hz apart as the key estimate was tuned at, 6 Hz lost confidence
        let log2n: vDSP_Length = rate <= 48_000 ? 14 : 15
        let length = 1 << Int(log2n)
        let (low, high) = (max(Int(50 * Double(length) / rate), 2), min(Int(3_000 * Double(length) / rate), length / 2 - 2))
        guard low < high, let fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        (self.log2n, self.length, self.fft, self.low, self.high) = (log2n, length, fft, low, high)
        offset = Float(6_900 + 1_200 * log2(rate / Double(length) / 440))
        storage = .allocate(capacity: 3 * length + 2 * Self.bins)
        storage.initialize(repeating: 0, count: 3 * length + 2 * Self.bins)
        (window, samples, real) = (storage, storage + length, storage + 2 * length)
        (imaginary, frameBins, total) = (real + length / 2, real + length, real + length + Self.bins)
        // Hann over the length, so a full scale sine in both channels peaks at 1
        for n in 0..<length {
            window[n] = Float((1 - cos(2 * Double.pi * Double(n) / Double(length))) / Double(length))
        }
    }

    deinit {
        vDSP_destroy_fftsetup(fft)
        storage.deallocate()
    }

    func add(_ channels: Crossfade.Channels, count: Int) {
        var done = 0
        while done < count {
            let run = min(count - done, length - filled)
            Crossfade.mono((channels.left + done, channels.right + done), count: run, into: samples + filled)
            (done, filled) = (done + run, filled + run)
            guard filled == length else { continue }
            transform()
            samples.update(from: samples + length / 2, count: length / 2)
            filled = length / 2
        }
    }

    /// Nil when no frame had a peak
    func tone() -> Automix.Tone? {
        var (x, y, loudest): (Float, Float, Float) = (0, 0, 0)
        for b in 0..<Self.bins {
            let turn = 2 * Float.pi * Float(b % 100) / 100
            (x, y) = (x + total[b] * cos(turn), y + total[b] * sin(turn))
        }
        vDSP_maxv(total, 1, &loudest, vDSP_Length(Self.bins))
        guard loudest > 0 else { return nil }
        let turn = atan2(y, x) / (2 * Float.pi)
        let shift = turn >= 0.5 ? turn - 1 : turn
        var chroma = [Float](repeating: 0, count: 12)
        for b in 0..<Self.bins {
            let semitones = Float(b) / 100 - shift
            let nearest = semitones.rounded()
            let weight = cos(Float.pi * (semitones - nearest))
            chroma[(Int(nearest) + 12) % 12] += weight * weight * total[b]
        }
        let strongest = chroma.max() ?? 0
        return Automix.Tone(chroma: strongest > 0 ? chroma.map { $0 / strongest } : chroma, cents: shift * 100)
    }

    /// The full frame onto the histogram, every frame weighing the same
    private func transform() {
        let half = vDSP_Length(length / 2)
        // Windowed straight into split form, even samples real and odd imaginary
        vDSP_vmul(samples, 2, window, 2, real, 1, half)
        vDSP_vmul(samples + 1, 2, window + 1, 2, imaginary, 1, half)
        var split = DSPSplitComplex(realp: real, imagp: imaginary)
        vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
        vDSP_zvabs(&split, 1, real, 1, half)
        var top: Float = 0
        vDSP_maxv(real + low, 1, &top, vDSP_Length(high - low + 1))
        // Silent as the sound end counts it, so what follows the end of a tail never votes
        guard top > Crossfade.silence else { return }
        let quiet = top / 100
        for k in low...high {
            let m = real[k]
            guard m > quiet, m > real[k - 1], m >= real[k + 1] else { continue }
            let (a, b, c) = (log(real[k - 1] + 1e-12), log(m), log(real[k + 1] + 1e-12))
            let curve = a - 2 * b + c
            let q = curve < 0 ? min(max(0.5 * (a - c) / curve, -0.5), 0.5) : 0
            frameBins[(Int((1_200 * log2(Float(k) + q) + offset).rounded()) % Self.bins + Self.bins) % Self.bins] += m
        }
        var sum: Float = 0
        vDSP_sve(frameBins, 1, &sum, vDSP_Length(Self.bins))
        guard sum > 0 else { return }
        var scale = 1 / sum
        vDSP_vsma(frameBins, 1, &scale, total, 1, total, 1, vDSP_Length(Self.bins))
        vDSP_vclr(frameBins, 1, vDSP_Length(Self.bins))
    }
}
