import Accelerate

/// The beat model's input as torchaudio makes it, built as frames are decoded, mono at 22,050 Hz, a periodic Hann window
/// of 1,024 every 441 frames centred on its frame, magnitudes over √1,024, 128 unnormalised Slaney mel bands from 30 Hz to 11 kHz, then log of 1 + 1,000x
final class BeatMel {
    /// The model's window
    static let seconds = 30.0
    static let framesPerSecond = rate / Double(hop)
    static let windowFrames = Int(seconds * framesPerSecond)
    static let bands = 128
    private static let rate = 22_050.0
    private static let log2n: vDSP_Length = 10
    private static let length: Int = 1 << log2n
    private static let half = length / 2
    private static let hop = 441
    /// Samples spent before they are dropped from the front, so dropping is rare and the buffer stays small
    private static let spent = 8_192

    /// Its frames so far, `bands` each
    private(set) var mel: [Float] = []
    private let resampler: Resampler?
    private let fft: FFTSetup
    /// Mono at 22,050 Hz from `base` on, while a frame still reaches it
    private var samples: [Float] = []
    private var base = 0
    private var count = 0
    private var next = 0
    private var mono: [Float] = []
    /// One frame windowed, its spectrum's halves, its magnitudes and its bands
    private let frame: UnsafeMutablePointer<Float>
    private let real: UnsafeMutablePointer<Float>
    private let imaginary: UnsafeMutablePointer<Float>
    private let magnitudes: UnsafeMutablePointer<Float>
    private let banded: UnsafeMutablePointer<Float>

    /// For about `seconds` of frames at `rate`
    init?(rate: Double, seconds: Double) {
        if rate == Self.rate {
            resampler = nil
        } else {
            guard let resampler = Resampler(from: rate, to: Self.rate) else { return nil }
            self.resampler = resampler
        }
        guard let fft = vDSP_create_fftsetup(Self.log2n, FFTRadix(kFFTRadix2)) else { return nil }
        self.fft = fft
        frame = .allocate(capacity: Self.length)
        real = .allocate(capacity: Self.half)
        imaginary = .allocate(capacity: Self.half)
        magnitudes = .allocate(capacity: Self.half + 1)
        banded = .allocate(capacity: Self.bands)
        mel.reserveCapacity((Int(seconds * Self.framesPerSecond) + 2) * Self.bands)
        samples.reserveCapacity(Self.spent + Self.length + Self.spent)
    }

    deinit {
        vDSP_destroy_fftsetup(fft)
        frame.deallocate()
        real.deallocate()
        imaginary.deallocate()
        magnitudes.deallocate()
        banded.deallocate()
    }

    var frames: Int { mel.count / Self.bands }

    func add(_ channels: Crossfade.Channels, count: Int) {
        guard count > 0 else { return }
        if mono.count < count { mono = [Float](repeating: 0, count: count) }
        mono.withUnsafeMutableBufferPointer { mono in
            guard let mono = mono.baseAddress else { return }
            Crossfade.mono(channels, count: count, into: mono)
            if let resampler { resampler.add(mono, count: count, take) } else { take(mono, count) }
        }
    }

    /// The input has ended, its last frames reflected past the end as torch pads them
    func finish() {
        resampler?.finish(take)
        guard count > 0 else { return }
        while next <= count / Self.hop {
            transform(next)
            next += 1
        }
    }

    /// The model's 1,500 frames from frame `first`, silent where there are none
    func window(from first: Int) -> [Float] {
        let bands = Self.bands
        var input = [Float](repeating: 0, count: Self.windowFrames * bands)
        let (from, to) = (max(first, 0), min(first + Self.windowFrames, frames))
        if from < to {
            input.replaceSubrange((from - first) * bands..<(to - first) * bands, with: mel[from * bands..<to * bands])
        }
        return input
    }

    private func take(_ run: UnsafePointer<Float>, _ taken: Int) {
        samples.append(contentsOf: UnsafeBufferPointer(start: run, count: taken))
        count += taken
        // Strictly, as the first frame reflects sample 512 too
        while next * Self.hop + Self.half < count {
            transform(next)
            next += 1
        }
        let spent = max(next * Self.hop - Self.half, 0) - base
        if spent >= Self.spent {
            samples.removeFirst(spent)
            base += spent
        }
    }

    /// Frame `t`, centred on sample `t` × 441, onto `mel`
    private func transform(_ t: Int) {
        let first = t * Self.hop - Self.half
        samples.withUnsafeBufferPointer { samples in
            guard let start = samples.baseAddress else { return }
            if first >= base, first + Self.length <= count {
                vDSP_vmul(start + (first - base), 1, Self.window, 1, frame, 1, vDSP_Length(Self.length))
            } else {
                for j in 0..<Self.length {
                    frame[j] = start[reflected(first + j) - base] * Self.window[j]
                }
            }
        }
        var split = DSPSplitComplex(realp: real, imagp: imaginary)
        frame.withMemoryRebound(to: DSPComplex.self, capacity: Self.half) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(Self.half))
        }
        vDSP_fft_zrip(fft, &split, 1, Self.log2n, FFTDirection(kFFTDirection_Forward))
        // Packed, the Nyquist bin's real part in the first's imaginary
        let (dc, nyquist) = (real[0], imaginary[0])
        vDSP_zvabs(&split, 1, magnitudes, 1, vDSP_Length(Self.half))
        magnitudes[0] = abs(dc)
        magnitudes[Self.half] = abs(nyquist)
        let filters = Self.filters
        filters.weights.withUnsafeBufferPointer { weights in
            guard let weights = weights.baseAddress else { return }
            for band in 0..<Self.bands {
                vDSP_dotpr(magnitudes + filters.bins[band], 1, weights + filters.offsets[band], 1, banded + band, vDSP_Length(filters.counts[band]))
            }
            var (scale, n) = (Float(1_000), Int32(Self.bands))
            vDSP_vsmul(banded, 1, &scale, banded, 1, vDSP_Length(Self.bands))
            vvlog1pf(banded, banded, &n)
            mel.append(contentsOf: UnsafeBufferPointer(start: banded, count: Self.bands))
        }
    }

    /// Sample `i` with the edges reflected, the edge sample itself not repeated
    private func reflected(_ i: Int) -> Int {
        var i = abs(i)
        if i >= count { i = 2 * (count - 1) - i }
        return min(max(i, base), count - 1)
    }

    /// Periodic Hann, taking off the forward transform's doubling and torch's √1,024 too
    private static let window: [Float] = (0..<length).map { n in
        Float((0.5 - 0.5 * cos(2 * Double.pi * Double(n) / Double(length))) / (2 * Double(length).squareRoot()))
    }

    /// Each band's triangle over the bins it covers, as torchaudio's `melscale_fbanks` builds them
    private static let filters: (bins: [Int], counts: [Int], offsets: [Int], weights: [Float]) = {
        let logStep = log(6.4) / 27
        func mel(_ hz: Double) -> Double { hz < 1_000 ? hz * 3 / 200 : 15 + log(hz / 1_000) / logStep }
        func hz(_ mel: Double) -> Double { mel < 15 ? mel * 200 / 3 : 1_000 * exp(logStep * (mel - 15)) }
        let (low, high) = (mel(30), mel(11_000))
        let points = (0...bands + 1).map { hz(low + (high - low) * Double($0) / Double(bands + 1)) }
        var (bins, counts, offsets, weights) = ([Int](), [Int](), [Int](), [Float]())
        for band in 0..<bands {
            let (left, centre, right) = (points[band], points[band + 1], points[band + 2])
            let covered = (0...half).compactMap { bin -> (Int, Float)? in
                let f = rate / 2 * Double(bin) / Double(half)
                let weight = max(0, min((f - left) / (centre - left), (right - f) / (right - centre)))
                return weight > 0 ? (bin, Float(weight)) : nil
            }
            bins.append(covered.first?.0 ?? 0)
            counts.append(covered.count)
            offsets.append(weights.count)
            weights += covered.map(\.1)
        }
        return (bins, counts, offsets, weights)
    }()
}
