import Foundation
import simd

extension Automix {
    /// Damping factor `1 / Q` for a 2nd-order Butterworth stage, cascaded for 24 dB an octave without resonant ringing
    static let butterworthK = 2.0.squareRoot()
    /// A frame's two channels, so each sum and gain is one expression for both
    typealias Pair = SIMD2<Float>
    typealias DoublePair = SIMD2<Double>

    /// Two one-pole low-passes in series over two lanes, vectorising stereo echo damping
    struct Lows {
        let coefficient: SIMD2<Float>
        var a: SIMD2<Float> = .zero
        var b: SIMD2<Float> = .zero

        static func pole(hz: Double, rate: Double) -> Float {
            1 - exp(-4 * quarterTurn * Float(hz) / Float(rate))
        }

        init(hz: Double, rate: Double) {
            coefficient = SIMD2<Float>(repeating: Self.pole(hz: hz, rate: rate))
        }

        @inline(__always)
        mutating func step(_ x: SIMD2<Float>) -> SIMD2<Float> {
            a += coefficient * (x - a)
            b += coefficient * (a - b)
            return b
        }

        @inline(__always)
        mutating func flush() {
            let limit = Pair(repeating: denormal)
            let absA = simd_abs(a)
            let absB = simd_abs(b)
            let clear = .!((absA .< .infinity) .& (absB .< .infinity)) .| ((absA .< limit) .& (absB .< limit))
            a.replace(with: 0, where: clear)
            b.replace(with: 0, where: clear)
        }
    }

    @inline(__always)
    static func sanitise(_ x: Pair) -> Pair {
        var x = x
        x.replace(with: 0, where: .!(simd_abs(x) .< .infinity))
        return x
    }

    /// Stereo TPT state-variable stage in SIMD2<Double>, unconditionally stable through fast cutoff sweeps
    private struct Stage {
        let a1: Double
        let a2: Double
        let a3: Double

        init(hz: Double, rate: Double) {
            let g = tan(.pi * min(hz, 0.49 * rate) / rate)
            a1 = 1 / (1 + g * (g + butterworthK))
            a2 = g * a1
            a3 = g * a2
        }

        @inline(__always)
        private func advance(_ x: DoublePair, _ z0: inout DoublePair, _ z1: inout DoublePair) -> (v1: DoublePair, v2: DoublePair) {
            let v3 = x - z1
            let v1 = a1 * z0 + a2 * v3
            let v2 = z1 + a2 * z0 + a3 * v3
            z0 = 2 * v1 - z0
            z1 = 2 * v2 - z1
            return (v1, v2)
        }

        /// Double filter states cannot hit subnormals within a buffer, so flushing runs per block
        static func flush(_ z0: inout DoublePair, _ z1: inout DoublePair) {
            let limit = DoublePair(repeating: Double(denormal))
            let abs0 = simd_abs(z0)
            let abs1 = simd_abs(z1)
            let clear = .!((abs0 .< .infinity) .& (abs1 .< .infinity)) .| ((abs0 .< limit) .& (abs1 .< limit))
            z0.replace(with: 0, where: clear)
            z1.replace(with: 0, where: clear)
        }

        @inline(__always)
        func stepLow(_ x: DoublePair, _ z0: inout DoublePair, _ z1: inout DoublePair) -> DoublePair {
            advance(x, &z0, &z1).v2
        }

        @inline(__always)
        func stepHigh(_ x: DoublePair, _ z0: inout DoublePair, _ z1: inout DoublePair) -> DoublePair {
            let (v1, v2) = advance(x, &z0, &z1)
            return x - butterworthK * v1 - v2
        }

        /// Exact Butterworth low-shelf stage: `y == x` at `gain == 1`, 12 dB/oct HPF at `gain == 0`, zero notches
        @inline(__always)
        func stepShelf(_ x: DoublePair, gain: Double, bandGain: Double, _ z0: inout DoublePair, _ z1: inout DoublePair) -> DoublePair {
            let (v1, v2) = advance(x, &z0, &z1)
            return x + (bandGain - butterworthK) * v1 + (gain - 1) * v2
        }
    }

    /// Stereo 2nd-order Butterworth high-pass, 12 dB an octave, stays at 90 degrees at corner so dry blending never cancels
    struct SweepHigh {
        private var stage: Stage
        private var z0: DoublePair = .zero
        private var z1: DoublePair = .zero

        init(hz: Double, rate: Double) { stage = Stage(hz: hz, rate: rate) }
        mutating func tune(hz: Double, rate: Double) { stage = Stage(hz: hz, rate: rate) }
        mutating func flush() { Stage.flush(&z0, &z1) }

        @inline(__always)
        mutating func run(_ x: Pair) -> Pair {
            let out = stage.stepHigh(DoublePair(Double(x.x), Double(x.y)), &z0, &z1)
            return Pair(Float(out.x), Float(out.y))
        }
    }

    /// Stereo 4th-order Linkwitz-Riley TPT-SVF, 24 dB an octave with flat Butterworth low-shelf bass trading
    struct Filter4 {
        private var stage: Stage
        private var z0a: DoublePair = .zero
        private var z1a: DoublePair = .zero
        private var z0b: DoublePair = .zero
        private var z1b: DoublePair = .zero

        init(hz: Double, rate: Double) { stage = Stage(hz: hz, rate: rate) }
        mutating func tune(hz: Double, rate: Double) { stage = Stage(hz: hz, rate: rate) }

        mutating func flush() {
            Stage.flush(&z0a, &z1a)
            Stage.flush(&z0b, &z1b)
        }

        @inline(__always)
        mutating func low(_ x: Pair) -> Pair {
            let s1 = stage.stepLow(DoublePair(Double(x.x), Double(x.y)), &z0a, &z1a)
            let s2 = stage.stepLow(s1, &z0b, &z1b)
            return Pair(Float(s2.x), Float(s2.y))
        }

        @inline(__always)
        mutating func high(_ x: Pair) -> Pair {
            let s1 = stage.stepHigh(DoublePair(Double(x.x), Double(x.y)), &z0a, &z1a)
            let s2 = stage.stepHigh(s1, &z0b, &z1b)
            return Pair(Float(s2.x), Float(s2.y))
        }

        @inline(__always)
        mutating func shelf(_ x: Pair, gain: Double, bandGain: Double) -> Pair {
            let s1 = stage.stepShelf(DoublePair(Double(x.x), Double(x.y)), gain: gain, bandGain: bandGain, &z0a, &z1a)
            let s2 = stage.stepShelf(s1, gain: gain, bandGain: bandGain, &z0b, &z1b)
            return Pair(Float(s2.x), Float(s2.y))
        }

        /// Cascaded Butterworth low-shelf, yielding exact `|H| = (w^4 + bass w0^4) / (w^4 + w0^4)` with zero retuning
        @inline(__always)
        mutating func shelf(_ x: Pair, bass: Double) -> Pair {
            let gain = bass.squareRoot()
            return shelf(x, gain: gain, bandGain: gain.squareRoot() * butterworthK)
        }
    }
}
