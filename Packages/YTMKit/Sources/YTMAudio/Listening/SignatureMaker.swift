import Accelerate
import Foundation
import zlib

/// Shazam's fingerprint of a stretch of sound
public struct AudioSignature: Equatable, Sendable {
    public let data: Data
    public let milliseconds: Int
}

/// Picks the loudest peaks of 16 kHz mono sound as it comes, keeping them alone. The bands, spreads and scales are
/// Shazam's, so nothing matches with any of them changed
final class SignatureMaker {
    static let rate = 16_000.0
    private static let log2n: vDSP_Length = 11
    private static let length = 1 << log2n
    private static let half = length / 2
    private static let bins = half + 1
    private static let hop = 128
    /// A power of two past the 91 passes a peak is held against
    private static let rows = 128
    private static let capacity = 4 * length
    /// Passes behind the newest, whose spread the newer ones have reached
    private static let judged = 46
    private static let spreadBack = [1, 3, 6]
    /// Bins beside a peak and passes around it that it has to outdo
    private static let beside = [-10, -7, -4, -3, 1, 2, 5, 8]
    private static let around = [53, 45] + Array(stride(from: 91, through: 56, by: -7)) + Array(stride(from: 42, through: 7, by: -7))
    private static let quietest: Float = 1 / 64
    /// Of a 64th of a bin
    private static let hertz = Float(rate) / Float(length * 64)

    private let fft: FFTSetup
    /// One block holding everything below
    private let storage: UnsafeMutablePointer<Float>
    /// Rings of the last passes' powers, as heard and spread
    private let powers: UnsafeMutablePointer<Float>
    private let spread: UnsafeMutablePointer<Float>
    private let samples: UnsafeMutablePointer<Float>
    private let window: UnsafeMutablePointer<Float>
    private let frame: UnsafeMutablePointer<Float>
    private let real: UnsafeMutablePointer<Float>
    private let imaginary: UnsafeMutablePointer<Float>
    /// The next pass's first sample, and where the samples end
    private var start = 0
    private var filled: Int
    private var passes = 0
    private var heard = 0
    /// Each band's peaks as sent, and the pass of its last
    private var bands = [(peaks: Data, pass: Int)](repeating: (Data(), 0), count: 4)

    init?() {
        guard let fft = vDSP_create_fftsetup(Self.log2n, FFTRadix(kFFTRadix2)) else { return nil }
        self.fft = fft
        // The first pass is silence but for its last hop
        filled = Self.length - Self.hop
        let ring = Self.rows * Self.bins
        let total = 2 * ring + Self.capacity + 3 * Self.length
        storage = .allocate(capacity: total)
        storage.initialize(repeating: 0, count: total)
        powers = storage
        spread = powers + ring
        samples = spread + ring
        window = samples + Self.capacity
        frame = window + Self.length
        real = frame + Self.length
        imaginary = real + Self.half
        // Hann without its zero ends, scaled to 16-bit samples, less the transform's doubling, for powers over 2^17
        let scale = 32_768 / (2 * Double(1 << 17).squareRoot())
        for n in 0..<Self.length {
            window[n] = Float((0.5 - 0.5 * cos(2 * Double.pi * Double(n + 1) / Double(Self.length + 1))) * scale)
        }
    }

    deinit {
        vDSP_destroy_fftsetup(fft)
        storage.deallocate()
    }

    var seconds: Double { Double(heard) / Self.rate }

    func add(_ sound: UnsafePointer<Float>, count: Int) {
        heard += count
        var taken = 0
        while taken < count {
            if filled == Self.capacity {
                filled -= start
                samples.update(from: samples + start, count: filled)
                start = 0
            }
            let run = min(count - taken, Self.capacity - filled)
            (samples + filled).update(from: sound + taken, count: run)
            taken += run
            filled += run
            while filled - start >= Self.length {
                transform(samples + start)
                start += Self.hop
            }
        }
    }

    /// Of everything heard so far
    var signature: AudioSignature {
        var peaks = Data()
        for (band, kept) in bands.enumerated() where !kept.peaks.isEmpty {
            peaks.appendLittle(0x6003_0040 + UInt32(band))
            peaks.appendLittle(UInt32(kept.peaks.count))
            peaks.append(kept.peaks)
            peaks.append(contentsOf: repeatElement(0, count: -kept.peaks.count & 3))
        }
        let size = UInt32(peaks.count + 8)
        let samples = UInt32(heard) + UInt32(Self.rate * 0.24)
        // Two markers and the rate's code, the zeros unused
        let header: [UInt32] = [size, 0x9411_9C00, 0, 0, 0, 3 << 27, 0, 0, samples, 0x7C_0000, 0x4000_0000, size]
        var body = Data(capacity: header.count * 4 + peaks.count)
        for word in header { body.appendLittle(word) }
        body.append(peaks)
        let checksum = body.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        var data = Data(capacity: body.count + 8)
        data.appendLittle(0xCAFE_2580 as UInt32)
        data.appendLittle(UInt32(truncatingIfNeeded: checksum))
        data.append(body)
        return AudioSignature(data: data, milliseconds: Int(seconds * 1_000))
    }

    /// The pass `back` of the next
    private func row(_ ring: UnsafeMutablePointer<Float>, back: Int) -> UnsafeMutablePointer<Float> {
        ring + ((passes - back) & (Self.rows - 1)) * Self.bins
    }

    private func transform(_ sound: UnsafePointer<Float>) {
        vDSP_vmul(sound, 1, window, 1, frame, 1, vDSP_Length(Self.length))
        var split = DSPSplitComplex(realp: real, imagp: imaginary)
        frame.withMemoryRebound(to: DSPComplex.self, capacity: Self.half) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(Self.half))
        }
        vDSP_fft_zrip(fft, &split, 1, Self.log2n, FFTDirection(kFFTDirection_Forward))
        let power = row(powers, back: 0)
        vDSP_zvmags(&split, 1, power, 1, vDSP_Length(Self.half))
        // Packed, the Nyquist bin's real part in the first's imaginary
        power[0] = real[0] * real[0]
        power[Self.half] = imaginary[0] * imaginary[0]

        // Each bin the loudest of itself and the two above, then of the passes since
        let wide = row(spread, back: 0)
        let inner = vDSP_Length(Self.bins - 2)
        vDSP_vmax(power, 1, power + 1, 1, wide, 1, inner)
        vDSP_vmax(wide, 1, power + 2, 1, wide, 1, inner)
        wide[Self.bins - 2] = power[Self.bins - 2]
        wide[Self.bins - 1] = power[Self.bins - 1]
        var loudest = wide
        for back in Self.spreadBack {
            let earlier = row(spread, back: back)
            vDSP_vmax(earlier, 1, loudest, 1, earlier, 1, vDSP_Length(Self.bins))
            loudest = earlier
        }
        passes += 1
        if passes >= Self.judged { keepPeaks() }
    }

    private func keepPeaks() {
        let power = row(powers, back: Self.judged), near = row(spread, back: Self.judged + 3)
        for bin in 10..<Self.bins - 10 {
            let peak = power[bin]
            guard peak >= Self.quietest, peak >= near[bin - 1],
                  Self.beside.allSatisfy({ peak > near[bin + $0] }),
                  Self.around.allSatisfy({ peak > row(spread, back: $0)[bin - 1] })
            else { continue }
            let level = Self.level(peak), below = Self.level(power[bin - 1]), above = Self.level(power[bin + 1])
            let bend = 2 * level - below - above
            guard bend > 0 else { continue }
            // Between bins, by the parabola through its neighbours
            let place = Float(bin * 64) + (above - below) * 32 / bend
            guard let band = Self.band(place * Self.hertz),
                  let size = UInt16(exactly: level.rounded(.down)), let spot = UInt16(exactly: place.rounded(.down))
            else { continue }
            keep(pass: passes - Self.judged, size: size, spot: spot, in: band)
        }
    }

    private func keep(pass: Int, size: UInt16, spot: UInt16, in band: Int) {
        // A gap past a byte is sent as the pass itself
        if pass - bands[band].pass >= 255 {
            bands[band].peaks.append(255)
            bands[band].peaks.appendLittle(UInt32(pass))
            bands[band].pass = pass
        }
        bands[band].peaks.append(UInt8(pass - bands[band].pass))
        bands[band].peaks.appendLittle(size)
        bands[band].peaks.appendLittle(spot)
        bands[band].pass = pass
    }

    private static func level(_ power: Float) -> Float {
        log(max(power, quietest)) * 1_477.3 + 6_144
    }

    private static func band(_ hertz: Float) -> Int? {
        switch hertz {
        case 250..<520: 0
        case 520..<1_450: 1
        case 1_450..<3_500: 2
        case 3_500..<5_501: 3
        default: nil
        }
    }
}

private extension Data {
    mutating func appendLittle(_ value: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
