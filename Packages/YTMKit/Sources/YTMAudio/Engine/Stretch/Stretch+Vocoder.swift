import Accelerate

extension Stretch {
    /// A phase vocoder with identity phase locking, played at speed 1 through each onset with the phases of the
    /// partials it starts reset, so beats stay single and sharp
    final class Vocoder {
        static let hop = 512
        private static let size = 2_048
        private static let half = size / 2
        /// Frames over which the analysis offset moves onto a lock and back
        private static let ease = 4
        /// Frames over which phases wind back to the song's once at speed 1
        private static let settleFrames = 16
        /// Leave a full synthesis window for the last rotated phases to drain.
        static let settleLength = settleFrames * hop + size
        /// How far from a frame, in frames played, the onsets it may lock to lie
        private static let reach = half + hop * (1 + ease)
        /// Power rise across an onset that marks a peak region as part of the attack
        private static let transientRise: Float = 4
        /// Steeper power rise needed below `resetBin`, so kick attacks reset while sustained bass stays continuous
        private static let bassTransientRise: Float = 16

        /// Packed spectra of both channels
        private struct Spectra {
            let leftReal, leftImag, rightReal, rightImag: UnsafeMutablePointer<Float>
        }

        private static let sharedDFT: (forward: SharedDFT, inverse: SharedDFT)? = {
            guard let forward = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(size), .FORWARD),
                  let inverse = vDSP_DFT_zrop_CreateSetup(forward, vDSP_Length(size), .INVERSE) else { return nil }
            return (SharedDFT(setup: forward), SharedDFT(setup: inverse))
        }()

        private let curve: Stretch
        private let input: Input
        private let onsets: Onsets
        private let forward: vDSP_DFT_Setup
        private let inverse: vDSP_DFT_Setup
        private let arena: Arena
        private let peaks: UnsafeMutablePointer<Int>
        /// Peak regions below about 150 Hz keep their phase through a reset so bass stays continuous
        private let resetBin: Int
        private let window: UnsafeMutablePointer<Float>
        private let synthesis: UnsafeMutablePointer<Float>
        private let frameLeft: UnsafeMutablePointer<Float>
        private let frameRight: UnsafeMutablePointer<Float>
        private let packedReal: UnsafeMutablePointer<Float>
        private let packedImag: UnsafeMutablePointer<Float>
        private var current: Spectra
        private var last: Spectra
        /// Scratch spectra for the frame a hop back and for the windows either side of an onset
        private let other: Spectra
        private let theta: UnsafeMutablePointer<Float>
        private let cosine: UnsafeMutablePointer<Float>
        private let sine: UnsafeMutablePointer<Float>
        private let power: UnsafeMutablePointer<Float>
        private let peakTheta: UnsafeMutablePointer<Float>
        private let sumLeft: UnsafeMutablePointer<Float>
        private let sumRight: UnsafeMutablePointer<Float>
        /// Blocks hand on the input as it is with the transforms idle, while no frame under them is off speed 1 or
        /// turned
        private(set) var dry = true
        /// The output frame the next block starts at
        private var next = 0
        private var frame = 0
        /// Blocks still to drop before the first whole one
        private var discards = 0
        private var primed = false
        private var phasesClear = true
        private var settleLeft = 0
        private var lastAnalysis = 0
        private var lastLock: Int?
        /// The first frame of the run synthesised at speed 1 with clear phases, nil while stretched
        private var cleanSince: Int?

        init?(curve: Stretch, input: Input, rate: Double) {
            let (n, half) = (Self.size, Self.half)
            guard let dft = Self.sharedDFT, let onsets = Onsets(input: input, rate: rate) else { return nil }
            let (forward, inverse) = (dft.forward.setup, dft.inverse.setup)
            arena = Arena([n, n, n, n] + Array(repeating: half, count: 19) + [n, n])
            let s = arena.slices
            (window, synthesis, frameLeft, frameRight, packedReal, packedImag) = (s[0], s[1], s[2], s[3], s[4], s[5])
            current = Spectra(leftReal: s[6], leftImag: s[7], rightReal: s[8], rightImag: s[9])
            last = Spectra(leftReal: s[10], leftImag: s[11], rightReal: s[12], rightImag: s[13])
            other = Spectra(leftReal: s[14], leftImag: s[15], rightReal: s[16], rightImag: s[17])
            (theta, cosine, sine, power, peakTheta, sumLeft, sumRight) = (s[18], s[19], s[20], s[21], s[22], s[23], s[24])
            peaks = .allocate(capacity: half)
            peaks.initialize(repeating: 0, count: half)
            vDSP_hann_window(window, vDSP_Length(n), Int32(vDSP_HANN_DENORM))
            // A round trip through the real transforms scales by 2n, and squared Hann overlaps sum to 3n over 8 hops
            var scale = Float(1 / (2 * Double(n) * Double(n) / Double(Self.hop) * 3 / 8))
            vDSP_vsmul(window, 1, &scale, synthesis, 1, vDSP_Length(n))
            resetBin = min(half, Int((150 * Double(n) / rate).rounded(.up)))
            (self.curve, self.input, self.onsets, self.forward, self.inverse) = (curve, input, onsets, forward, inverse)
        }

        deinit {
            peaks.deallocate()
        }

        /// Every input frame the next step reads lies before this
        var needs: Int {
            if dry, !stretched(next) { return curve.song(at: next) + Self.hop }
            // The tracker reads furthest, every window ends short of where it is advanced to at speeds within 30 percent
            let y = dry ? next - Self.hop : frame * Self.hop
            return curve.song(at: y + Self.reach) + Self.half + onsets.lookahead
        }

        /// The most input frames held at once before an append
        static func held(rate: Double) -> Int {
            // A block and a reach either side at the fastest speed, a window, a reset's read back, the tracker's
            Int((1.3 * Double(4 * hop + 2 * reach)).rounded(.up)) + half + size + Onsets.span(rate: rate)
        }

        /// Writes the next block or primes towards it, true when it wrote one
        func step(into block: Frames) -> Bool {
            input.drop(before: oldest)
            if dry {
                if !stretched(next) {
                    input.read(at: curve.song(at: next), count: Self.hop, into: block)
                    next += Self.hop
                    return true
                }
                restart()
            }
            addFrame(at: frame * Self.hop)
            frame += 1
            let keep = discards == 0
            if keep {
                block.left.update(from: sumLeft, count: Self.hop)
                block.right.update(from: sumRight, count: Self.hop)
                next += Self.hop
            } else {
                discards -= 1
            }
            shift(sumLeft)
            shift(sumRight)
            // Every frame under the next block but the one still to come is already clean
            if keep, let cleanSince, cleanSince <= next - Self.hop, !stretched(next) { dry = true }
            return keep
        }

        /// Starts a hop before the next block in the state a run at speed 1 with clear phases has there, so its
        /// output is what a vocoder run throughout gives
        private func restart() {
            let y = next - Self.hop
            // Idling began with theta zeroed, stale sums shift out over the discarded blocks as their last hop is clear
            (frame, discards, dry, primed, cleanSince, lastLock) = (y / Self.hop, Self.size / Self.hop - 1, false, false, nil, nil)
            // The first frame can lock to onsets a reach back
            onsets.restart(after: curve.song(at: y - Self.reach) - 1)
        }

        /// The earliest input frame any later step reads, a restart's included
        private var oldest: Int {
            let back = curve.song(at: next - Self.hop - Self.reach)
            // An onset reset reads furthest back of the vocoder's own, under a window before its lock
            return min(onsets.earliest(after: back - 1), back - Self.size)
        }

        /// Some frame under the block from `b` is off speed 1
        private func stretched(_ b: Int) -> Bool {
            stride(from: b - Self.hop, through: b + Self.half, by: Self.hop).contains { !curve.unity(at: $0) }
        }

        private func shift(_ sum: UnsafeMutablePointer<Float>) {
            sum.update(from: sum + Self.hop, count: Self.size - Self.hop)
            vDSP_vclr(sum + Self.size - Self.hop, 1, vDSP_Length(Self.hop))
        }

        private func addFrame(at y: Int) {
            let (half, hop) = (Self.half, Self.hop)
            let nominal = curve.songFrames(Double(y))
            onsets.advance(through: curve.song(at: y + Self.reach) + half)
            onsets.discard(before: curve.song(at: y - Self.reach) - half)
            let atOne = curve.unity(at: y)
            let (analysis, lock) = atOne ? (Stretch.nearest(nominal), nil) : analysisFrame(at: y, nominal: nominal)
            let advance = analysis - lastAnalysis
            load(current, from: analysis - half)
            if primed {
                // A jump onto speed 1 still turns, or the first dry frame would not join the last stretched one
                if advance != hop {
                    propagate(advance: advance, analysis: analysis)
                    phasesClear = false
                    settleLeft = 0
                }
                if atOne {
                    if !phasesClear { settle() }
                } else {
                    settleLeft = 0
                    if !phasesClear, let lock, lock != lastLock { resetTransientRegions(onset: lock) }
                }
            }
            primed = true
            lastAnalysis = analysis
            lastLock = lock
            cleanSince = atOne && phasesClear ? cleanSince ?? y : nil
            swap(&current, &last)
            if !phasesClear {
                var count = Int32(half - 1)
                vvsincosf(sine + 1, cosine + 1, theta + 1, &count)
            }
            synthesise(last.leftReal, last.leftImag, frameLeft, sumLeft)
            synthesise(last.rightReal, last.rightImag, frameRight, sumRight)
        }

        /// Winds every phase turn linearly to 0, so the stream rejoins the dry signal without a dip
        private func settle() {
            if settleLeft == 0 { settleLeft = Self.settleFrames }
            settleLeft -= 1
            let half = vDSP_Length(Self.half)
            if settleLeft == 0 {
                vDSP_vclr(theta, 1, half)
                phasesClear = true
            } else {
                var scale = Float(settleLeft) / Float(settleLeft + 1)
                vDSP_vsmul(theta, 1, &scale, theta, 1, half)
            }
        }

        /// The analysis frame for frame `y` and the onset it is locked to, eased towards the nearest onset outside a lock
        private func analysisFrame(at y: Int, nominal: Double) -> (Int, Int?) {
            let core = Double(Self.half + Self.hop)
            let ease = Double(Self.reach) - core
            var best: (onset: Int, offset: Int)?
            var nearest = Double(Self.reach)
            for i in 0..<onsets.count {
                let x = onsets[i]
                let landing = curve.playedFrames(Double(x))
                let distance = abs(Double(y) - landing)
                if distance < nearest {
                    nearest = distance
                    best = (x, x - Stretch.nearest(landing))
                }
            }
            guard let (onset, offset) = best else { return (Stretch.nearest(nominal), nil) }
            if nearest < core { return (y + offset, onset) }
            // The move onto a lock is spread over several frames, a switch between two locks still jumps
            let weight = 1 - (nearest - core) / ease
            return (Stretch.nearest(nominal + weight * (Double(y + offset) - nominal)), nil)
        }

        /// Zeroes the turn of whole peak regions that rise sharply across the onset, sustained partials keep their phase
        private func resetTransientRegions(onset x: Int) {
            let n = Self.size
            // The later window peaks just after the attack, the earlier one ends at it
            load(other, from: x - n)
            stereoPower(other, into: power, scratch: sine)
            load(other, from: x - 3 * n / 8)
            stereoPower(other, into: cosine, scratch: sine)
            let power = self.power
            let cosine = self.cosine
            let theta = self.theta
            let rawPower = UnsafeRawPointer(power)
            let rawCosine = UnsafeRawPointer(cosine)
            @inline(__always)
            func resetIfTransient(from low: Int, to end: Int, rise: Float) {
                guard end > low else { return }
                var vBefore = SIMD4<Float>.zero
                var vAfter = SIMD4<Float>.zero
                var k = low
                while k + 4 <= end {
                    vBefore += rawPower.loadUnaligned(fromByteOffset: k &* 4, as: SIMD4<Float>.self)
                    vAfter += rawCosine.loadUnaligned(fromByteOffset: k &* 4, as: SIMD4<Float>.self)
                    k += 4
                }
                var before = vBefore.sum()
                var after = vAfter.sum()
                while k < end {
                    before += power[k]
                    after += cosine[k]
                    k += 1
                }
                if after > rise * before {
                    for k in low..<end { theta[k] = 0 }
                }
            }
            // Reset bass phase only on a sharp low-end attack out of quiet, leaving sustained bass continuous
            resetIfTransient(from: 1, to: resetBin, rise: Self.bassTransientRise)
            // Split regions from the attack spectrum already in `cosine` instead of the pre-onset frame.
            let count = findPeaks(cosine)
            let peaks = self.peaks
            var start = resetBin
            // After digital silence there are no peaks, so the whole band above the floor is one region
            for i in 0..<max(count, 1) {
                if i + 1 < count, peaks[i + 1] <= resetBin { continue }
                let end = regionEnd(i, count, cosine)
                if end > start {
                    resetIfTransient(from: start, to: end, rise: Self.transientRise)
                    start = end
                }
            }
        }

        /// Reads and transforms one stereo frame, the frame buffers are written over later by synthesis
        private func load(_ spectra: Spectra, from start: Int) {
            let n = Self.size
            input.read(at: start, count: n, into: (frameLeft, frameRight))
            Stretch.transform(forward, frameLeft, window: window, count: n, packed: (packedReal, packedImag), into: (spectra.leftReal, spectra.leftImag))
            Stretch.transform(forward, frameRight, window: window, count: n, packed: (packedReal, packedImag), into: (spectra.rightReal, spectra.rightImag))
        }

        private func stereoPower(_ spectra: Spectra, into output: UnsafeMutablePointer<Float>, scratch: UnsafeMutablePointer<Float>) {
            let half = vDSP_Length(Self.half)
            var left = DSPSplitComplex(realp: spectra.leftReal, imagp: spectra.leftImag)
            var right = DSPSplitComplex(realp: spectra.rightReal, imagp: spectra.rightImag)
            vDSP_zvmags(&left, 1, output, 1, half)
            vDSP_zvmags(&right, 1, scratch, 1, half)
            vDSP_vadd(output, 1, scratch, 1, output, 1, half)
        }

        /// Identity phase locking, each peak turns by its frequency times the output hop less the analysis advance
        private func propagate(advance: Int, analysis: Int) {
            let (n, hop) = (Self.size, Self.hop)
            // Only a forward advance up to half a window avoids phase aliasing, else read from a hop back
            let direct = advance >= hop / 4 && advance <= Self.half
            stereoPower(current, into: power, scratch: cosine)
            let count = findPeaks(power)
            if direct {
                let stretch = Double(hop) / Double(advance) - 1
                let binTurn = 2 * Double.pi * Double(advance) / Double(n)
                for i in 0..<count {
                    let k = peaks[i]
                    let expected = binTurn * Double(k)
                    let unwrapped = expected + principal(turn(k, from: last, to: current) - expected)
                    peakTheta[i] = Float(principal(Double(theta[k]) + unwrapped * stretch))
                }
            } else {
                load(other, from: analysis - hop - Self.half)
                for i in 0..<count { peakTheta[i] = Float(principal(Double(theta[peaks[i]]) + turn(peaks[i], from: other, to: last))) }
            }
            var start = 1
            for i in 0..<count {
                let end = regionEnd(i, count, power)
                let turn = peakTheta[i]
                for b in start..<end { theta[b] = turn }
                start = end
            }
        }

        /// Local maxima of nearest neighbours only, so a weak partial three bins from a strong one keeps its own
        private func findPeaks(_ power: UnsafeMutablePointer<Float>) -> Int {
            let peaks = self.peaks
            let end = Self.half - 1
            var count = 0
            var k = 2
            var prev = power[1]
            var curr = power[2]
            while k < end {
                let next = power[k + 1]
                if curr >= next {
                    if curr > 1e-18, curr > prev {
                        peaks[count] = k
                        count += 1
                    }
                    // `k + 1` can't beat `k`, so jump straight to `k + 2`
                    k += 2
                    if k < end {
                        prev = next
                        curr = power[k]
                    }
                } else {
                    prev = curr
                    curr = next
                    k += 1
                }
            }
            return count
        }

        /// A region ends after the quietest bin between its peak and the next
        private func regionEnd(_ i: Int, _ count: Int, _ power: UnsafeMutablePointer<Float>) -> Int {
            guard i + 1 < count else { return Self.half }
            let peaks = self.peaks
            var low = peaks[i] + 1
            var lowPower = power[low]
            let nextPeak = peaks[i + 1]
            var j = low + 1
            while j < nextPeak {
                let v = power[j]
                if v < lowPower {
                    low = j
                    lowPower = v
                }
                j += 1
            }
            return low + 1
        }

        /// Phase turn of one bin between two frames, read from the loudest of left, right and their sum now
        private func turn(_ k: Int, from older: Spectra, to newer: Spectra) -> Double {
            let (lr, li, rr, ri) = (current.leftReal[k], current.leftImag[k], current.rightReal[k], current.rightImag[k])
            let (leftLevel, rightLevel) = (lr * lr + li * li, rr * rr + ri * ri)
            let sumLevel = (lr + rr) * (lr + rr) + (li + ri) * (li + ri)
            let useSum = sumLevel >= leftLevel && sumLevel >= rightLevel
            let useLeft: Float = useSum || leftLevel >= rightLevel ? 1 : 0
            let useRight: Float = useSum || leftLevel < rightLevel ? 1 : 0
            let a = (useLeft * newer.leftReal[k] + useRight * newer.rightReal[k], useLeft * newer.leftImag[k] + useRight * newer.rightImag[k])
            let b = (useLeft * older.leftReal[k] + useRight * older.rightReal[k], useLeft * older.leftImag[k] + useRight * older.rightImag[k])
            let re = Double(a.0) * Double(b.0) + Double(a.1) * Double(b.1)
            let im = Double(a.1) * Double(b.0) - Double(a.0) * Double(b.1)
            return atan2(im, re)
        }

        /// Every turn kept passes here, so one sample that isn't finite can't spoil the phases for good
        private func principal(_ x: Double) -> Double {
            x.isFinite ? x - 2 * Double.pi * (x / (2 * Double.pi)).rounded() : 0
        }

        private func synthesise(_ real: UnsafeMutablePointer<Float>, _ imag: UnsafeMutablePointer<Float>, _ signal: UnsafeMutablePointer<Float>, _ sum: UnsafeMutablePointer<Float>) {
            let (n, half) = (Self.size, Self.half)
            var spectrum: DSPSplitComplex
            if phasesClear {
                vDSP_DFT_Execute(inverse, real, imag, packedReal, packedImag)
                spectrum = DSPSplitComplex(realp: packedReal, imagp: packedImag)
            } else {
                var bins = DSPSplitComplex(realp: real + 1, imagp: imag + 1)
                var turn = DSPSplitComplex(realp: cosine + 1, imagp: sine + 1)
                var out = DSPSplitComplex(realp: packedReal + 1, imagp: packedImag + 1)
                vDSP_zvmul(&bins, 1, &turn, 1, &out, 1, vDSP_Length(half - 1), 1)
                packedReal[0] = real[0]
                packedImag[0] = imag[0]
                // Scratch takes the result so the spectrum stays whole for the next frame's turns
                vDSP_DFT_Execute(inverse, packedReal, packedImag, other.leftReal, other.leftImag)
                spectrum = DSPSplitComplex(realp: other.leftReal, imagp: other.leftImag)
            }
            signal.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ztoc(&spectrum, 1, $0, 2, vDSP_Length(half)) }
            vDSP_vma(signal, 1, synthesis, 1, sum, 1, sum, 1, vDSP_Length(n))
        }
    }

    /// One block of zeroed floats cut into slices on 64 byte boundaries, so vector code takes the same path in every
    /// instance and output stays bit identical
    final class Arena {
        let slices: [UnsafeMutablePointer<Float>]
        private let base: UnsafeMutableRawPointer

        init(_ counts: [Int]) {
            let padded = counts.map { ($0 + 15) & ~15 }
            let floats = padded.reduce(0, +)
            base = .allocate(byteCount: floats * MemoryLayout<Float>.stride, alignment: 64)
            let start = base.initializeMemory(as: Float.self, repeating: 0, count: floats)
            var offset = 0
            slices = padded.map { size in
                defer { offset += size }
                return start + offset
            }
        }

        deinit { base.deallocate() }
    }

    /// Windows a real `signal` in place and transforms it, packed as the real transforms take it
    static func transform(
        _ setup: vDSP_DFT_Setup, _ signal: UnsafeMutablePointer<Float>, window: UnsafePointer<Float>, count n: Int,
        packed: (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>), into out: (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>)
    ) {
        vDSP_vmul(signal, 1, window, 1, signal, 1, vDSP_Length(n))
        var split = DSPSplitComplex(realp: packed.0, imagp: packed.1)
        signal.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
        vDSP_DFT_Execute(setup, packed.0, packed.1, out.0, out.1)
    }
}
