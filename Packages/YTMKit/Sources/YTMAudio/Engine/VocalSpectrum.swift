import Accelerate
import CoreML

/// One FFT and its scratch space stay with the reader across windows and channels
final class VocalSpectrum {
    enum Kind {
        case events
        case vocals

        var rate: Int { self == .events ? 16_000 : 44_100 }
        var length: Int { self == .events ? 160_000 : 1_323_000 }
        var hop: Int { self == .events ? 160 : 1_024 }
        var outputCount: Int { self == .events ? 250 : 1_292 }
        var shape: [Int] {
            self == .events ? [1, 1, bands, length / hop] : [outputCount, 2 * bins]
        }
    }

    private struct InvalidInput: Error {}

    private static let bands = 128
    private static let bins = 1_487
    private let kind: Kind
    private let log2n: vDSP_Length
    private let fft: FFTSetup
    private let window: [Float]
    private let frame: UnsafeMutablePointer<Float>
    private let real: UnsafeMutablePointer<Float>
    private let imaginary: UnsafeMutablePointer<Float>
    private let power: UnsafeMutablePointer<Float>

    init?(_ kind: Kind) {
        self.kind = kind
        log2n = kind == .events ? 9 : 12
        guard let fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        self.fft = fft
        let length = 1 << log2n
        let width = kind == .events ? 400 : length
        let period = Double(kind == .events ? width - 1 : width)
        var window = [Float](repeating: 0, count: length)
        for i in 0..<width {
            // Halve the Hann coefficients to undo the doubled forward real FFT
            window[(length - width) / 2 + i] = Float(0.25 - 0.25 * cos(2 * Double.pi * Double(i) / period))
        }
        self.window = window
        frame = .allocate(capacity: 2 * length + length / 2)
        real = frame + length
        imaginary = real + length / 2
        power = imaginary + length / 2
    }

    deinit {
        frame.deallocate()
        vDSP_destroy_fftsetup(fft)
    }

    func fill(_ samples: [Float], start: Int, channel: Int, into input: MLMultiArray, mono: Bool = false) throws {
        try Task.checkCancellation()
        let events = kind == .events
        let shape = kind.shape
        let rows = shape[shape.count - 2], columns = shape[shape.count - 1]
        let frames = events ? columns : rows
        let hop = kind.hop, length = kind.length
        guard (0...samples.count).contains(start), (0..<(events ? 1 : 2)).contains(channel),
              !mono || (!events && channel == 0), input.dataType == .float32, input.shape.map(\.intValue) == shape else { throw InvalidInput() }
        let end = start + min(length, samples.count - start)
        try input.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, strides in
            guard strides.suffix(2).elementsEqual([columns, 1]), buffer.count >= rows * columns,
                  let output = buffer.baseAddress else { throw InvalidInput() }
            try samples.withUnsafeBufferPointer { source in
                let segment = UnsafeBufferPointer(rebasing: source[start..<end])
                for t in 0..<frames {
                    try Task.checkCancellation()
                    let first = t * hop - window.count / 2
                    let destination = output + (events ? t : t * columns + channel * Self.bins)
                    if first >= segment.count {
                        vDSP_vclr(destination, events ? frames : 1, vDSP_Length(events ? Self.bands : (mono ? columns : Self.bins)))
                        continue
                    }
                    prepare(segment, first: first, length: length)
                    var split = transform()
                    if events {
                        vDSP_zvmags(&split, 1, power, 1, vDSP_Length(window.count / 2))
                        let f = Self.filters
                        for band in 0..<Self.bands {
                            destination[band * frames] = f.sum(band, over: power)
                        }
                    } else {
                        vDSP_zvabs(&split, 1, destination, 1, vDSP_Length(Self.bins))
                        if mono { (destination + Self.bins).update(from: destination, count: Self.bins) }
                    }
                }
            }
            if events {
                var floor: Float = 1e-7, scale: Float = 0.2, offset: Float = 0.9
                var count = Int32(rows * columns)
                vDSP_vthr(output, 1, &floor, output, 1, vDSP_Length(count))
                vvlogf(output, output, &count)
                vDSP_vsmsa(output, 1, &scale, &offset, output, 1, vDSP_Length(count))
            }
        }
    }

    private func prepare(_ segment: UnsafeBufferPointer<Float>, first: Int, length: Int) {
        let events = kind == .events
        if first >= 0, first + window.count + (events ? 1 : 0) <= segment.count, let base = segment.baseAddress {
            let start = base + first
            let count = vDSP_Length(window.count)
            if events {
                var coefficient: Float = -0.97
                vDSP_vsma(start, 1, &coefficient, start + 1, 1, frame, 1, count)
                vDSP_vmul(frame, 1, window, 1, frame, 1, count)
            } else {
                vDSP_vmul(start, 1, window, 1, frame, 1, count)
            }
            return
        }
        // Pre-emphasis follows zero padding and shortens the signal by one before reflection
        let last = length - (events ? 2 : 1)
        for j in window.indices {
            let position = abs(first + j)
            let i = position > last ? 2 * last - position : position
            let sample = i < segment.count ? segment[i] : 0
            let next = events && i + 1 < segment.count ? segment[i + 1] : 0
            frame[j] = window[j] * (events ? next - 0.97 * sample : sample)
        }
    }

    private func transform() -> DSPSplitComplex {
        let half = window.count / 2
        var split = DSPSplitComplex(realp: real, imagp: imaginary)
        frame.withMemoryRebound(to: DSPComplex.self, capacity: half) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
        }
        vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
        // Both models discard Nyquist, which vDSP packs into the imaginary part of DC
        imaginary[0] = 0
        return split
    }

    // Kaldi's triangles are linear in mel, each bin contributes to at most two bands
    private static let filters: FilterBank = {
        var covered = [[(Int, Float)]](repeating: [], count: bands)
        let step = log1p(7_000.0 / 700) / Double(bands + 1)
        for bin in 1..<256 {
            let hz = Double(bin) * 16_000 / 512
            let position = log1p(hz / 700) / step
            let left = Int(position)
            let fraction = Float(position - Double(left))
            if covered.indices.contains(left - 1) { covered[left - 1].append((bin, 1 - fraction)) }
            if covered.indices.contains(left) { covered[left].append((bin, fraction)) }
        }
        return FilterBank(covered)
    }()
}
