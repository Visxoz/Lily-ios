import Accelerate

extension Stretch {
    /// Finds onsets ahead of the vocoder on a fixed input grid, so they never depend on how output is asked for
    final class Onsets {
        private static let size = 512
        private static let hop = 128
        private static let ring = 128
        private static let capacity = 64
        /// Frames summed either side of a candidate attack
        private static let step = 64
        private static let fineStep = 16
        /// Flux a peak must pass to count
        private static let threshold: Float = 2

        /// Immutable DFT setup shared across onset trackers so blends never recreate it
        private struct SharedDFT: @unchecked Sendable {
            let setup: vDSP_DFT_Setup
        }

        private static let sharedDFT = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(size), .FORWARD).map(SharedDFT.init)

        /// A peak must be the largest flux within this many hops either side
        private let reach: Int
        /// About 1500 Hz
        private let lowestBin: Int
        private let input: Input
        private let setup: vDSP_DFT_Setup
        private let arena: Arena
        private let window: UnsafeMutablePointer<Float>
        private let left: UnsafeMutablePointer<Float>
        private let right: UnsafeMutablePointer<Float>
        private let packedReal: UnsafeMutablePointer<Float>
        private let packedImag: UnsafeMutablePointer<Float>
        private let real: UnsafeMutablePointer<Float>
        private let imag: UnsafeMutablePointer<Float>
        private var level: UnsafeMutablePointer<Float>
        private var previous: UnsafeMutablePointer<Float>
        private let flux: UnsafeMutablePointer<Float>
        private let energy: UnsafeMutablePointer<Float>
        private let sums: UnsafeMutablePointer<Float>
        private let found: UnsafeMutablePointer<Int>
        private var first = 0
        private var analysed = 0
        private var decided = 0
        private var head = 0
        private(set) var count = 0

        /// Idle until restarted
        init?(input: Input, rate: Double) {
            guard let setup = Self.sharedDFT?.setup else { return nil }
            reach = Self.reach(rate: rate)
            lowestBin = min(max(Int((1_500 * Double(Self.size) / rate).rounded()), 1), Self.size / 2 - 1)
            let (n, half, span) = (Self.size, Self.size / 2, Self.size + 2 * Self.step + 1)
            arena = Arena([n, span, span, half, half, half, half, half, half, Self.ring, span, span])
            let s = arena.slices
            (window, left, right, packedReal, packedImag, real) = (s[0], s[1], s[2], s[3], s[4], s[5])
            (imag, level, previous, flux, energy, sums) = (s[6], s[7], s[8], s[9], s[10], s[11])
            vDSP_hann_window(window, vDSP_Length(n), Int32(vDSP_HANN_DENORM))
            found = .allocate(capacity: Self.capacity)
            found.initialize(repeating: 0, count: Self.capacity)
            (self.input, self.setup) = (input, setup)
        }

        deinit {
            found.deallocate()
        }

        /// How far past the frame it is advanced through it reads
        var lookahead: Int { Self.size + reach * Self.hop }

        /// About 50 ms of hops up to 160 kHz, the ring's limit past it
        private static func reach(rate: Double) -> Int { min(ring / 2 - 1, Int((0.05 * rate / Double(hop)).rounded())) }

        /// The most frames it reads past the frame it is advanced through and before the frame a restart covers
        static func span(rate: Double) -> Int { 3 * size + 2 * hop + 3 * reach(rate: rate) * hop }

        /// Starts afresh, finding every onset after `frame` as a tracker run throughout would
        func restart(after frame: Int) {
            first = start(after: frame)
            (analysed, decided, head, count) = (first, first + reach + 1, 0, 0)
        }

        /// The earliest frame a restart after `frame` reads
        func earliest(after frame: Int) -> Int { start(after: frame) * Self.hop - Self.size / 2 }

        /// The first hop analysed, so every attack an onset after `frame` can come from is decided with flux either side
        private func start(after frame: Int) -> Int { Int((Double(frame - Self.size) / Double(Self.hop)).rounded(.down)) - 2 * reach }

        /// Onset frames in order, oldest first
        subscript(index: Int) -> Int { found[(head + index) % Self.capacity] }

        /// Makes every onset at or before `frame` known
        func advance(through frame: Int) {
            while decided * Self.hop - Self.size / 2 <= frame {
                while analysed <= decided + reach {
                    analyse(analysed)
                    analysed += 1
                }
                decide(decided)
                decided += 1
            }
        }

        func discard(before frame: Int) {
            while count > 0, found[head] < frame {
                head = (head + 1) % Self.capacity
                count -= 1
            }
        }

        private func analyse(_ t: Int) {
            let band = vDSP_Length(Self.size / 2 - lowestBin)
            input.read(at: t * Self.hop - Self.size / 2, count: Self.size, into: (left, right))
            magnitude(left, into: level)
            magnitude(right, into: packedReal)
            let levelBand = level + lowestBin
            let rightBand = packedReal + lowestBin
            vDSP_vadd(levelBand, 1, rightBand, 1, levelBand, 1, band)
            var scale = Float(100) / Float(Self.size)
            vDSP_vsmul(levelBand, 1, &scale, levelBand, 1, band)
            var length = Int32(band)
            vvlog1pf(levelBand, levelBand, &length)
            var rise: Float = 0
            if t > first {
                // Only bins above about 1500 Hz, where steady low tones and beating chords cannot fake an attack
                vDSP_vsub(previous + lowestBin, 1, levelBand, 1, packedReal, 1, band)
                var zero: Float = 0
                vDSP_vthr(packedReal, 1, &zero, packedReal, 1, band)
                vDSP_sve(packedReal, 1, &rise, band)
            }
            swap(&previous, &level)
            flux[t & (Self.ring - 1)] = rise
        }

        private func magnitude(_ signal: UnsafeMutablePointer<Float>, into output: UnsafeMutablePointer<Float>) {
            Stretch.transform(setup, signal, window: window, count: Self.size, packed: (packedReal, packedImag), into: (real, imag))
            // Only transform magnitudes above `lowestBin`, as lower bins are ignored by onset flux
            var spectrum = DSPSplitComplex(realp: real + lowestBin, imagp: imag + lowestBin)
            vDSP_zvabs(&spectrum, 1, output + lowestBin, 1, vDSP_Length(Self.size / 2 - lowestBin))
        }

        private func decide(_ t: Int) {
            let mask = Self.ring - 1
            let value = flux[t & mask]
            guard value > Self.threshold else { return }
            for j in 1...reach where flux[(t - j) & mask] >= value || flux[(t + j) & mask] > value { return }
            var total: Float = 0
            for j in -reach...reach { total += flux[(t + j) & mask] }
            guard value * Float(2 * reach + 1) > 1.5 * total else { return }
            append(attack(near: t * Self.hop))
        }

        /// The frame where the energy of the first difference steps up most within the analysis window
        private func attack(near centre: Int) -> Int {
            let s = Self.step
            let span = Self.size + 2 * s
            let start = centre - Self.size / 2 - s - 1
            input.read(at: start, count: span + 1, into: (left, right))
            vDSP_vsub(left, 1, left + 1, 1, energy, 1, vDSP_Length(span))
            vDSP_vsq(energy, 1, energy, 1, vDSP_Length(span))
            vDSP_vsub(right, 1, right + 1, 1, sums, 1, vDSP_Length(span))
            vDSP_vma(sums, 1, sums, 1, energy, 1, energy, 1, vDSP_Length(span))
            vDSP_vswsum(energy, 1, sums, 1, vDSP_Length(span - s + 1), vDSP_Length(s))
            var (best, bestScore) = (s, -Float.infinity)
            for i in s...(span - s) where sums[i] - sums[i - s] > bestScore {
                bestScore = sums[i] - sums[i - s]
                best = i
            }
            // A short window then finds the sharpest relative rise either side, a short burst leaves the long step flat
            let f = Self.fineStep
            var total: Float = 0
            vDSP_sve(energy, 1, &total, vDSP_Length(span))
            let floor = 0.01 * total * Float(f) / Float(span) + .leastNormalMagnitude
            vDSP_vswsum(energy, 1, sums, 1, vDSP_Length(span - f + 1), vDSP_Length(f))
            var (fine, fineScore) = (best, -Float.infinity)
            for i in max(f, best - s)...min(span - f, best + s) {
                let score = (sums[i] + floor) / (sums[i - f] + floor)
                if score > fineScore {
                    fineScore = score
                    fine = i
                }
            }
            return start + 1 + fine
        }

        private func append(_ onset: Int) {
            // The oldest goes when full, fine while the vocoder discards those passed
            if count == Self.capacity {
                head = (head + 1) % Self.capacity
                count -= 1
            }
            found[(head + count) % Self.capacity] = onset
            count += 1
        }
    }
}
