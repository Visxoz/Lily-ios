import Accelerate

/// Beat This! uses centred, reflected windows and unnormalised Slaney mel bands.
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

    /// Immutable FFT setup shared across instances so each window avoids rebuilding twiddle tables
    private struct SharedFFT: @unchecked Sendable {
        let setup: FFTSetup
    }

    /// Immutable mel filterbank kept in contiguous raw buffers so hot frames avoid array bounds checks
    private struct FilterBank: @unchecked Sendable {
        let bins: UnsafePointer<Int>
        let counts: UnsafePointer<Int>
        let offsets: UnsafePointer<Int>
        let weights: UnsafePointer<Float>
    }

    /// Immutable Hann window kept in a raw buffer for direct vDSP reads
    private struct SharedWindow: @unchecked Sendable {
        let base: UnsafePointer<Float>
    }

    private static let sharedFFT = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)).map(SharedFFT.init)

    /// Its frames so far, `bands` each
    private(set) var mel: [Float] = []
    private let resampler: Resampler?
    private let fft: FFTSetup
    /// Mono at 22,050 Hz from `base` on, while a frame still reaches it
    private var samples: [Float] = []
    private var base = 0
    private var count = 0
    private var next = 0
    private var finished = false
    /// One contiguous block holding windowed frame, split spectrum, magnitudes and mel bands
    private let storage: UnsafeMutablePointer<Float>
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
        guard let fft = Self.sharedFFT?.setup else { return nil }
        self.fft = fft
        let total = Self.length + Self.half + Self.half + (Self.half + 1) + Self.bands
        storage = .allocate(capacity: total)
        frame = storage
        real = frame + Self.length
        imaginary = real + Self.half
        magnitudes = imaginary + Self.half
        banded = magnitudes + (Self.half + 1)
        mel.reserveCapacity((Int(seconds * Self.framesPerSecond) + 2) * Self.bands)
        samples.reserveCapacity(Self.spent + Self.length + Self.spent)
    }

    deinit {
        storage.deallocate()
    }

    var frames: Int { mel.count / Self.bands }

    /// Takes the mono `Track.Meters` already downmixed
    func add(mono: UnsafePointer<Float>, count: Int) {
        guard count > 0, !finished else { return }
        if let resampler { resampler.add(mono, count: count, take) } else { take(mono, count) }
    }

    /// The input has ended, its last frames reflected past the end as torch pads them
    func finish() {
        guard !finished else { return }
        finished = true
        resampler?.finish(take)
        if count > 0 {
            while next <= count / Self.hop {
                transform(next)
                next += 1
            }
        }
        samples = []
        // Batch the log scaling across every frame in one vector pass rather than 128 floats at a time
        guard !mel.isEmpty else { return }
        var scale: Float = 1_000
        var n = Int32(mel.count)
        mel.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_vsmul(base, 1, &scale, base, 1, vDSP_Length(buffer.count))
            vvlog1pf(base, base, &n)
        }
    }

    /// Takes the window and clears the buffer, reusing `mel`'s storage in place whenever `first >= 0`.
    func takeWindow(from first: Int) -> [Float] {
        finish()
        let bands = Self.bands
        let total = Self.windowFrames * bands
        let maxKeptCapacity = total + total / 4
        if first == 0, mel.capacity <= maxKeptCapacity, mel.capacity >= total {
            var out = mel
            mel = []
            if out.count > total {
                out.removeLast(out.count - total)
            } else if out.count < total {
                out.append(contentsOf: repeatElement(0, count: total - out.count))
            }
            return out
        }
        if first > 0, mel.count >= total, mel.capacity <= maxKeptCapacity {
            let to = min(first + Self.windowFrames, frames)
            var out = mel
            mel = []
            out.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                if first < to {
                    let copyCount = (to - first) * bands
                    base.update(from: base + first * bands, count: copyCount)
                    if copyCount < total { vDSP_vclr(base + copyCount, 1, vDSP_Length(total - copyCount)) }
                } else {
                    vDSP_vclr(base, 1, vDSP_Length(total))
                }
            }
            if out.count > total { out.removeLast(out.count - total) }
            return out
        }
        let out = window(from: first)
        mel = []
        return out
    }

    /// The model's 1,500 frames from frame `first`, silent where there are none, finishing first if not yet scaled
    func window(from first: Int) -> [Float] {
        finish()
        let bands = Self.bands
        let total = Self.windowFrames * bands
        if first == 0, mel.count == total { return mel }
        let (from, to) = (max(first, 0), min(first + Self.windowFrames, frames))
        return Array(unsafeUninitializedCapacity: total) { buffer, initializedCount in
            guard let base = buffer.baseAddress else {
                initializedCount = 0
                return
            }
            if from < to {
                let dstStart = (from - first) * bands
                let copyCount = (to - from) * bands
                if dstStart > 0 { vDSP_vclr(base, 1, vDSP_Length(dstStart)) }
                mel.withUnsafeBufferPointer { src in
                    if let srcBase = src.baseAddress {
                        (base + dstStart).initialize(from: srcBase + from * bands, count: copyCount)
                    }
                }
                let tail = total - (dstStart + copyCount)
                if tail > 0 { vDSP_vclr(base + dstStart + copyCount, 1, vDSP_Length(tail)) }
            } else {
                vDSP_vclr(base, 1, vDSP_Length(total))
            }
            initializedCount = total
        }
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
        let win = Self.window.base
        samples.withUnsafeBufferPointer { samples in
            guard let start = samples.baseAddress else { return }
            if first >= base, first + Self.length <= count {
                vDSP_vmul(start + (first - base), 1, win, 1, frame, 1, vDSP_Length(Self.length))
            } else {
                for j in 0..<Self.length {
                    frame[j] = start[reflected(first + j) - base] * win[j]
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
        let f = Self.filters
        for band in 0..<Self.bands {
            let c = f.counts[band]
            let m = magnitudes + f.bins[band]
            let w = f.weights + f.offsets[band]
            var sum: Float = 0
            // Narrow low-frequency bands cost more in C call overhead than an inline dot product
            if c <= 8 {
                for k in 0..<c { sum += m[k] * w[k] }
            } else {
                vDSP_dotpr(m, 1, w, 1, &sum, vDSP_Length(c))
            }
            banded[band] = sum
        }
        mel.append(contentsOf: UnsafeBufferPointer(start: banded, count: Self.bands))
    }

    /// Sample `i` with the edges reflected, the edge sample itself not repeated
    private func reflected(_ i: Int) -> Int {
        var i = abs(i)
        if i >= count { i = 2 * (count - 1) - i }
        return min(max(i, base), count - 1)
    }

    /// Periodic Hann, taking off the forward transform's doubling and torch's √1,024 too
    private static let window: SharedWindow = {
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: length)
        for n in 0..<length {
            buffer[n] = Float((0.5 - 0.5 * cos(2 * Double.pi * Double(n) / Double(length))) / (2 * Double(length).squareRoot()))
        }
        return SharedWindow(base: UnsafePointer(buffer))
    }()

    /// Each band's triangle over the bins it covers, as torchaudio's `melscale_fbanks` builds them
    private static let filters: FilterBank = {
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
        let meta = UnsafeMutablePointer<Int>.allocate(capacity: 3 * bands)
        let binsPtr = meta
        let countsPtr = meta + bands
        let offsetsPtr = meta + 2 * bands
        binsPtr.initialize(from: bins, count: bands)
        countsPtr.initialize(from: counts, count: bands)
        offsetsPtr.initialize(from: offsets, count: bands)
        let weightsPtr = UnsafeMutablePointer<Float>.allocate(capacity: max(weights.count, 1))
        if !weights.isEmpty { weightsPtr.initialize(from: weights, count: weights.count) }
        return FilterBank(
            bins: UnsafePointer(binsPtr), counts: UnsafePointer(countsPtr),
            offsets: UnsafePointer(offsetsPtr), weights: UnsafePointer(weightsPtr)
        )
    }()
}
