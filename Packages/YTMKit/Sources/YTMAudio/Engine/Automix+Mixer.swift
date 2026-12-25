import Accelerate
import Foundation
import simd

/// Mixes a planned blend, its filters and echoes
extension Automix {
    /// How much of each echo feeds the next
    private static let feedback: Float = 0.45
    /// How long the beat sent to the echo crossfades into its own start, in seconds, shorter ticks
    static let edgeSeconds = 0.01
    /// The echo's damping, each repeat darker and thinner, in Hz
    private static let echoLowHz = 4_000.0
    private static let echoHighHz = 150.0
    /// How far a sweep's low-pass falls on the outgoing item, from open, in Hz
    private static let sweepToHz = 300.0
    private static let openHz = 20_000.0
    /// Where the incoming item's high-pass starts, and where it is open by, in Hz
    private static let sweepFromHz = 1_200.0
    private static let openedHz = 15.0
    /// Precomputed log ratio for the sweep high-pass glide so retunes use exp instead of pow
    private static let sweepHighLogRatio = log(openedHz / sweepFromHz)
    /// How far into an unskewed sweep the incoming item is open, and the share of its opening blended to exact dry
    static let openBy: Float = 0.6
    private static let dryTail: Float = 0.1
    /// How often sweep filters are retuned, in frames
    private static let retuneFrames = 32
    /// Where skewed curves have the outgoing item out and the incoming in from, as a share of the blend, so two voices
    /// barely overlap, equal power between 0.4 and 0.6
    static let skew: Float = 0.6
    /// Most the shelf lifts a deck's lows to undo its fade, +12 dB, so a fade near silence doesn't blow up
    private static let maxBassLift: Float = 4
    /// Filter memory below this is flushed, as denormal floats are slow
    static let denormal: Float = 1e-20
    /// Damping factor `1 / Q` for a 2nd-order Butterworth stage, cascaded for 24 dB an octave without resonant ringing
    private static let butterworthK = 2.0.squareRoot()
    /// A frame's two channels, so each sum and gain is one expression for both
    private typealias Pair = SIMD2<Float>
    private typealias DoublePair = SIMD2<Double>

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
    private static func sanitise(_ x: Pair) -> Pair {
        var x = x
        x.replace(with: 0, where: .!(simd_abs(x) .< .infinity))
        return x
    }

    /// From Double, as `Float.pi` rounds down where Rust's rounds to nearest
    private static let quarterTurn = Float(Double.pi / 2)

    /// Equal-power curves in and out at `t` through a blend, keeping the loudness steady where linear ones dip
    /// midway
    static func equalPower(_ t: Float) -> (rise: Float, fall: Float) {
        let angle = min(max(t, 0), 1) * quarterTurn
        return (sin(angle), max(cos(angle), 0))
    }

    /// Eased from 0 to 1, so a change neither clicks nor lingers
    @inline(__always)
    private static func ease(_ s: Float) -> Float {
        let s = min(max(s, 0), 1)
        return s * s * (3 - 2 * s)
    }

    /// Blends a high-passed signal back to exact dry over the final `dryTail` of its opening, avoiding corner notches
    @inline(__always)
    private static func blendDryTail(_ filtered: Pair, dry: Pair, progress: Float) -> Pair {
        guard progress > 1 - dryTail else { return filtered }
        return filtered + (dry - filtered) * ease((progress - (1 - dryTail)) / dryTail)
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
    private struct SweepHigh {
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
    private struct Filter4 {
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
            let gain: Double
            let bandGain: Double
            if bass <= 0 {
                (gain, bandGain) = (0, 0)
            } else {
                gain = bass.squareRoot()
                bandGain = gain.squareRoot() * butterworthK
            }
            return shelf(x, gain: gain, bandGain: bandGain)
        }
    }

    /// Mixes a blend in its style, a class so its filters and echoes carry on from one buffer to the next
    final class Mixer {
        private var state: State

        init(frames: Int, style: Style, rate: Double) {
            let beat = switch style {
            case .echo(let beat), .skip(let beat): max(beat, 1)
            default: 0
            }
            state = State(frames: frames, style: style, rate: rate, beat: beat)
        }

        deinit {
            state.line.deallocate()
        }

        /// Mixes `count` frames from the blend's frame `position` into `out` from `offset`, which is also each side's
        /// frame of its gain ramp, a nil side has ended and is silence, though an echo rings on
        func mix(
            incoming: Crossfade.Channels?,
            outgoing: Crossfade.Channels?,
            gains: (incoming: Crossfade.Ramp, outgoing: Crossfade.Ramp),
            count: Int,
            at position: Int,
            into out: UnsafePointer<UnsafeMutablePointer<Float>>,
            offset: Int
        ) {
            // Allocate echo delay storage on first mix so unused or replanned plans hold zero bytes
            if state.beat > 0, state.line.isEmpty {
                let line = UnsafeMutableBufferPointer<Float>.allocate(capacity: 2 * state.beat)
                line.initialize(repeating: 0)
                state.line = line
            }
            // A local copy, so the loop's filter state needs no exclusivity checks
            var state = state
            defer { self.state = state }
            let slice = MixSlice(
                incoming: incoming, outgoing: outgoing, gains: gains, count: count,
                position: position, offset: offset, outLeft: out[0] + offset, outRight: out[1] + offset
            )
            switch state.style {
            case .blend(let trade):
                state.mixBlend(slice, trade: trade)
            case .sweep(let skewed):
                state.mixSweep(slice, skewed: skewed)
            case .echo:
                state.mixEcho(slice)
            case .skip:
                state.mixEcho(slice, crossing: min(state.beat, Int(PlaybackEngine.skipBlendSeconds * state.rate)))
            case .drop(let at, let rise):
                state.mixDrop(slice, at: at, rise: rise)
            case .fade(let curve):
                state.mixFade(slice, curve: curve)
            }
        }

        private struct MixSlice {
            let incoming: Crossfade.Channels?
            let outgoing: Crossfade.Channels?
            let gains: (incoming: Crossfade.Ramp, outgoing: Crossfade.Ramp)
            let count: Int
            let position: Int
            let offset: Int
            let outLeft: UnsafeMutablePointer<Float>
            let outRight: UnsafeMutablePointer<Float>
        }

        /// Flat value-type filter and delay state so hot sample loops avoid class exclusivity checks
        private struct State {
            let frames: Int
            let style: Style
            let rate: Double
            /// `1 / frames`, so a frame's place in the blend is a multiply
            let step: Float
            /// Frames the beat's tail crossfades into its own start over, so its repeats don't click
            let edge: Float
            /// The echo's beat, which `line` holds interleaved
            let beat: Int
            /// Precomputed sweep low-pass open corner and log ratio so retunes avoid pow
            let sweepOpenHz: Double
            let sweepLowLogRatio: Double
            /// The echo's delay line, lazily allocated on first mix and freed by the mixer
            var line = UnsafeMutableBufferPointer<Float>(start: nil, count: 0)
            var incomingBass: Filter4
            var outgoingBass: Filter4
            var outgoingFilter: Filter4
            var incomingSweep: SweepHigh
            var dampLow: Lows
            var dampHigh: Lows

            init(frames: Int, style: Style, rate: Double, beat: Int) {
                self.frames = frames
                self.style = style
                self.rate = rate
                self.beat = beat
                step = 1 / Float(max(frames, 1))
                sweepOpenHz = Automix.open(rate)
                sweepLowLogRatio = log(sweepToHz / sweepOpenHz)
                let outgoingHz = switch style {
                case .sweep, .drop: sweepOpenHz
                default: bassHz
                }
                incomingBass = Filter4(hz: bassHz, rate: rate)
                outgoingBass = Filter4(hz: bassHz, rate: rate)
                outgoingFilter = Filter4(hz: outgoingHz, rate: rate)
                incomingSweep = SweepHigh(hz: sweepFromHz, rate: rate)
                edge = max(Float(edgeSeconds * rate), 1)
                dampLow = Lows(hz: echoLowHz, rate: rate)
                dampHigh = Lows(hz: echoHighHz, rate: rate)
            }

            /// Divides a deck's fade back out of its lows, so bass doesn't sag mid-blend
            @inline(__always)
            private static func lift(_ fade: Float) -> Float {
                min(1 / fade, maxBassLift)
            }

            @inline(__always)
            private static func sample(_ channels: Crossfade.Channels?, _ frame: Int) -> Pair {
                channels.map { Pair($0.left[frame], $0.right[frame]) } ?? .zero
            }

            private static let vectorChunk = 256
            /// A chunk's inputs, incoming then outgoing, and its output, each left then right
            private typealias Lanes = (
                incL: UnsafePointer<Float>, incR: UnsafePointer<Float>, outgL: UnsafePointer<Float>, outgR: UnsafePointer<Float>,
                outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>
            )

            @inline(__always)
            private static func liftGains(_ fade: Float) -> (gain: Double, bandGain: Double) {
                if fade <= 1 / maxBassLift { return (2, 2) }
                let gain = Double(1 / fade).squareRoot()
                return (gain, gain.squareRoot() * butterworthK)
            }

            /// Runs `body` on four chunks of stack scratch of the size given, then a chunk of zeros an ended side reads
            @inline(__always)
            private static func withScratch(
                for slice: MixSlice, _ body: (_ base: UnsafeMutablePointer<Float>, _ chunk: Int, _ zeros: UnsafePointer<Float>) -> Void
            ) {
                let chunk = min(vectorChunk, slice.count)
                let needsZero = slice.incoming == nil || slice.outgoing == nil
                withUnsafeTemporaryAllocation(of: Float.self, capacity: (needsZero ? 5 : 4) * chunk) { scratch in
                    guard let base = scratch.baseAddress else { return }
                    let zeros = base + 4 * chunk
                    if needsZero { vDSP_vclr(zeros, 1, vDSP_Length(chunk)) }
                    body(base, chunk, UnsafePointer(zeros))
                }
            }

            /// Both sides' channels and the output's from `start` frames into a slice, an ended side as `zeros`
            @inline(__always)
            private static func lanes(_ slice: MixSlice, from start: Int, zeros: UnsafePointer<Float>) -> Lanes {
                (
                    slice.incoming.map { $0.left + start } ?? zeros, slice.incoming.map { $0.right + start } ?? zeros,
                    slice.outgoing.map { $0.left + start } ?? zeros, slice.outgoing.map { $0.right + start } ?? zeros,
                    slice.outLeft + start, slice.outRight + start
                )
            }

            /// Equal-power crossfade with a fixed-160 Hz 24 dB/oct Butterworth low-shelf bass trade, the deck holding the
            /// bass keeping it whole like a DJ with both faders up
            mutating func mixBlend(_ slice: MixSlice, trade: (at: Int, length: Int)?) {
                guard let trade else {
                    mixFade(slice, curve: .equalPower)
                    return
                }
                guard slice.count > 0 else { return }
                let length = max(trade.length, 1)
                let invLength = 1 / Float(length)
                let end = trade.at + length
                Self.withScratch(for: slice) { base, chunk, zeros in
                    let (tBuf, riseBuf, fallBuf, outGainBuf) = (base, base + chunk, base + 2 * chunk, base + 3 * chunk)
                    var start = 0
                    while start < slice.count {
                        let run = min(chunk, slice.count - start)
                        Self.fillEqualPower(
                            from: slice.position + start, step: step, count: run, tBuf: tBuf, rise: riseBuf, fall: fallBuf
                        )
                        // Reuse `tBuf` for incoming gain scaling once `fillEqualPower` is done with it
                        let incGain = Self.applyRamp(
                            slice.gains.incoming, offset: slice.offset + start, from: riseBuf, into: tBuf, count: run
                        )
                        let outGain = Self.applyRamp(
                            slice.gains.outgoing, offset: slice.offset + start, from: fallBuf, into: outGainBuf, count: run
                        )
                        let (incL, incR, outgL, outgR, outL, outR) = Self.lanes(slice, from: start, zeros: zeros)
                        let chunkFrame = slice.position + start
                        let preEnd = max(0, min(run, trade.at - chunkFrame))
                        let midEnd = max(preEnd, min(run, end - chunkFrame))
                        for j in 0..<preEnd {
                            let new = incomingBass.high(Pair(incL[j], incR[j]))
                            let (gain, bandGain) = Self.liftGains(fallBuf[j])
                            let old = outgoingFilter.shelf(Pair(outgL[j], outgR[j]), gain: gain, bandGain: bandGain)
                            let sum = new * incGain[j] + old * outGain[j]
                            outL[j] = sum.x
                            outR[j] = sum.y
                        }
                        for j in preEnd..<midEnd {
                            // Linear, so in-phase kicks still sum to one through the swap
                            let s = ease(Float(chunkFrame + j - trade.at) * invLength)
                            let gain = DoublePair(
                                Double(s * Self.lift(riseBuf[j])),
                                Double((1 - s) * Self.lift(fallBuf[j]))
                            ).squareRoot()
                            let bandGain = gain.squareRoot() * butterworthK
                            let new = incomingBass.shelf(Pair(incL[j], incR[j]), gain: gain.x, bandGain: bandGain.x)
                            let old = outgoingFilter.shelf(Pair(outgL[j], outgR[j]), gain: gain.y, bandGain: bandGain.y)
                            let sum = new * incGain[j] + old * outGain[j]
                            outL[j] = sum.x
                            outR[j] = sum.y
                        }
                        for j in midEnd..<run {
                            let (gain, bandGain) = Self.liftGains(riseBuf[j])
                            let new = incomingBass.shelf(Pair(incL[j], incR[j]), gain: gain, bandGain: bandGain)
                            let old = outgoingFilter.high(Pair(outgL[j], outgR[j]))
                            let sum = new * incGain[j] + old * outGain[j]
                            outL[j] = sum.x
                            outR[j] = sum.y
                        }
                        start += run
                    }
                }
                incomingBass.flush()
                outgoingFilter.flush()
            }

            /// A plain crossfade along `curve`, vectorised in 256-frame stack chunks
            mutating func mixFade(_ slice: MixSlice, curve: FadeCurve) {
                guard slice.count > 0 else { return }
                let chunk = min(Self.vectorChunk, slice.count)
                withUnsafeTemporaryAllocation(of: Float.self, capacity: 3 * chunk) { scratch in
                    guard let base = scratch.baseAddress else { return }
                    let (tBuf, riseBuf, fallBuf) = (base, base + chunk, base + 2 * chunk)
                    var one: Float = 1
                    var negTwo: Float = -2
                    var three: Float = 3
                    var start = 0
                    while start < slice.count {
                        let run = min(chunk, slice.count - start)
                        let n = vDSP_Length(run)
                        switch curve {
                        case .equalPower:
                            Self.fillEqualPower(
                                from: slice.position + start, step: step, count: run, tBuf: tBuf, rise: riseBuf, fall: fallBuf
                            )
                        case .linear:
                            Self.fillRamp(from: slice.position + start, step: step, count: run, into: riseBuf)
                        case .smooth:
                            Self.fillRamp(from: slice.position + start, step: step, count: run, into: tBuf)
                            vDSP_vsq(tBuf, 1, riseBuf, 1, n)
                            vDSP_vsmul(tBuf, 1, &negTwo, fallBuf, 1, n)
                            vDSP_vsadd(fallBuf, 1, &three, fallBuf, 1, n)
                            vDSP_vmul(riseBuf, 1, fallBuf, 1, riseBuf, 1, n)
                        }
                        if curve != .equalPower {
                            // Separate neg + add avoids vDSP FMA tail rounding differences across split packets
                            vDSP_vneg(riseBuf, 1, fallBuf, 1, n)
                            vDSP_vsadd(fallBuf, 1, &one, fallBuf, 1, n)
                        }
                        Self.applyRamp(slice.gains.incoming, offset: slice.offset + start, from: riseBuf, into: riseBuf, count: run)
                        Self.applyRamp(slice.gains.outgoing, offset: slice.offset + start, from: fallBuf, into: fallBuf, count: run)
                        let outL = slice.outLeft + start
                        let outR = slice.outRight + start
                        if let inc = slice.incoming, let outg = slice.outgoing {
                            vDSP_vmul(inc.left + start, 1, riseBuf, 1, outL, 1, n)
                            vDSP_vmul(outg.left + start, 1, fallBuf, 1, tBuf, 1, n)
                            vDSP_vadd(outL, 1, tBuf, 1, outL, 1, n)
                            vDSP_vmul(inc.right + start, 1, riseBuf, 1, outR, 1, n)
                            vDSP_vmul(outg.right + start, 1, fallBuf, 1, tBuf, 1, n)
                            vDSP_vadd(outR, 1, tBuf, 1, outR, 1, n)
                        } else if let inc = slice.incoming {
                            vDSP_vmul(inc.left + start, 1, riseBuf, 1, outL, 1, n)
                            vDSP_vmul(inc.right + start, 1, riseBuf, 1, outR, 1, n)
                        } else if let outg = slice.outgoing {
                            vDSP_vmul(outg.left + start, 1, fallBuf, 1, outL, 1, n)
                            vDSP_vmul(outg.right + start, 1, fallBuf, 1, outR, 1, n)
                        } else {
                            vDSP_vclr(outL, 1, n)
                            vDSP_vclr(outR, 1, n)
                        }
                        start += run
                    }
                }
            }

            private static func fillRamp(from position: Int, step: Float, count: Int, into dst: UnsafeMutablePointer<Float>) {
                guard count > 0 else { return }
                let n = vDSP_Length(count)
                var base = Float(position)
                var one: Float = 1
                var s = step
                // Exact integer indices before scaling keep split-packet runs bit-identical across chunk boundaries
                vDSP_vramp(&base, &one, dst, 1, n)
                vDSP_vsmul(dst, 1, &s, dst, 1, n)
                if dst[0] < 0 || dst[count - 1] > 1 {
                    var zero: Float = 0
                    vDSP_vclip(dst, 1, &zero, &one, dst, 1, n)
                }
            }

            private static func fillEqualPower(
                from position: Int, step: Float, count: Int,
                tBuf: UnsafeMutablePointer<Float>, rise: UnsafeMutablePointer<Float>, fall: UnsafeMutablePointer<Float>
            ) {
                guard count > 0 else { return }
                let n = vDSP_Length(count)
                var qt = quarterTurn
                fillRamp(from: position, step: step, count: count, into: tBuf)
                vDSP_vsmul(tBuf, 1, &qt, tBuf, 1, n)
                var n32 = Int32(count)
                vvsincosf(rise, fall, tBuf, &n32)
                if fall[count - 1] <= 0 {
                    var zero: Float = 0
                    vDSP_vthr(fall, 1, &zero, fall, 1, n)
                }
                // vvsincosf returns 0.99999994 at 0, snap frame 0 to exact unity
                if position == 0 {
                    rise[0] = 0
                    fall[0] = 1
                }
            }

            @discardableResult
            private static func applyRamp(
                _ ramp: Crossfade.Ramp, offset: Int,
                from src: UnsafePointer<Float>, into dst: UnsafeMutablePointer<Float>, count: Int
            ) -> UnsafePointer<Float> {
                if ramp.step == 0 {
                    guard ramp.from != 1 else { return src }
                    var factor = ramp.from
                    vDSP_vsmul(src, 1, &factor, dst, 1, vDSP_Length(count))
                    return UnsafePointer(dst)
                }
                if offset + count <= ramp.length {
                    var start = ramp.at(offset)
                    var step = ramp.step
                    vDSP_vrampmul(src, 1, &start, &step, dst, 1, vDSP_Length(count))
                    return UnsafePointer(dst)
                }
                for i in 0..<count {
                    dst[i] = src[i] * ramp.at(offset + i)
                }
                return UnsafePointer(dst)
            }

            /// The outgoing item's low-pass falls from open as the incoming's high-pass opens, skewed sweeps shift both
            /// onto the audible overlap
            mutating func mixSweep(_ slice: MixSlice, skewed: Bool) {
                let inStart: Float = skewed ? 1 - skew : 0
                let inSpan: Float = skewed ? skew * openBy : openBy
                let inEnd = inStart + inSpan
                let invInSpan = 1 / inSpan
                let invSkew = 1 / skew
                let invOverlap = 1 / (2 * skew - 1)
                let entry = min(edge, Float(frames) * dryTail)
                let invEntry = 1 / max(entry, 1)
                for i in 0..<slice.count {
                    let frame = slice.position + i
                    let t = Float(frame) * step
                    let opening = t >= inStart && t < inEnd
                    let fading = !skewed || t < skew
                    // By the blend's frame, so a split buffer tunes as a whole one
                    if frame.isMultiple(of: retuneFrames) {
                        if fading {
                            let outProgress = skewed ? min(t * invSkew, 1) : t
                            outgoingFilter.tune(hz: sweepOpenHz * exp(sweepLowLogRatio * Double(outProgress)), rate: rate)
                        }
                        if opening {
                            let u = (t - inStart) * invInSpan
                            incomingSweep.tune(hz: sweepFromHz * exp(sweepHighLogRatio * Double(u)), rate: rate)
                        }
                    }
                    // Skewed curves only move across 0.4..<0.6, skipping trig outside the overlap
                    let fade: (rise: Float, fall: Float)
                    if !skewed {
                        fade = equalPower(t)
                    } else if t <= 1 - skew {
                        fade = (0, 1)
                    } else if t >= skew {
                        fade = (1, 0)
                    } else {
                        fade = equalPower((t - (1 - skew)) * invOverlap)
                    }
                    let heard: Pair
                    if t < inStart {
                        heard = .zero
                    } else if opening {
                        let new = Self.sample(slice.incoming, i)
                        let u = (t - inStart) * invInSpan
                        heard = blendDryTail(incomingSweep.run(new), dry: new, progress: u) * fade.rise
                    } else {
                        heard = Self.sample(slice.incoming, i) * fade.rise
                    }
                    let fadingOut: Pair
                    if fading {
                        let old = Self.sample(slice.outgoing, i)
                        let low = outgoingFilter.low(old)
                        // Crossfade in from dry while the cold low-pass warms up at open cutoff so frame 0 never clicks
                        let shaped = Float(frame) < entry ? old + (low - old) * ease(Float(frame) * invEntry) : low
                        fadingOut = shaped * fade.fall
                    } else {
                        fadingOut = .zero
                    }
                    let sum = heard * slice.gains.incoming.at(slice.offset + i) + fadingOut * slice.gains.outgoing.at(slice.offset + i)
                    slice.outLeft[i] = sum.x
                    slice.outRight[i] = sum.y
                }
                outgoingFilter.flush()
                incomingSweep.flush()
            }

            /// The incoming rises under the dry outgoing with its bass held back, up within `rise` frames so a sung opening
            /// is heard, and is whole from `landing`, where the outgoing gives up its bass and is low-passed away
            mutating func mixDrop(_ slice: MixSlice, at landing: Int, rise: Int) {
                guard slice.count > 0 else { return }
                let at = min(max(landing, 0), frames)
                // The bass swaps over the edge ending on the landing, so the incoming's first downbeat has it all
                let open = max(min(Int(edge), frames / 2), 1)
                let swapStart = max(at - open, 0)
                let swapEnd = swapStart + open
                let invOpen = 1 / Float(open)
                // Never up faster than the swap, so an incoming with no lead-in starts without a click
                let rise = max(min(rise, at), open)
                let (riseStep, washStep) = (1 / Float(rise), 1 / Float(max(frames - at, 1)))
                Self.withScratch(for: slice) { base, chunk, zeros in
                    let (tBuf, riseBuf, fallBuf, spare) = (base, base + chunk, base + 2 * chunk, base + 3 * chunk)
                    var one: Float = 1
                    var start = 0
                    while start < slice.count {
                        let run = min(chunk, slice.count - start)
                        let chunkFrame = slice.position + start
                        // Exact ones outside each curve, so the dry outgoing and the whole incoming pass untouched
                        let rising = max(0, min(run, rise - chunkFrame))
                        if rising > 0 {
                            Self.fillEqualPower(from: chunkFrame, step: riseStep, count: rising, tBuf: tBuf, rise: riseBuf, fall: spare)
                        }
                        vDSP_vfill(&one, riseBuf + rising, 1, vDSP_Length(run - rising))
                        // The landing frame itself stays at one, as a curve's first value differs with where a packet splits
                        let held = max(0, min(run, at + 1 - chunkFrame))
                        vDSP_vfill(&one, fallBuf, 1, vDSP_Length(held))
                        if held < run {
                            Self.fillEqualPower(
                                from: chunkFrame + held - at, step: washStep, count: run - held, tBuf: tBuf, rise: spare, fall: fallBuf + held
                            )
                        }
                        let incGain = Self.applyRamp(
                            slice.gains.incoming, offset: slice.offset + start, from: riseBuf, into: riseBuf, count: run
                        )
                        let outGain = Self.applyRamp(
                            slice.gains.outgoing, offset: slice.offset + start, from: fallBuf, into: fallBuf, count: run
                        )
                        let (incL, incR, outgL, outgR, outL, outR) = Self.lanes(slice, from: start, zeros: zeros)
                        let preEnd = max(0, min(run, swapStart - chunkFrame))
                        let midEnd = max(preEnd, min(run, swapEnd - chunkFrame))
                        for j in 0..<preEnd {
                            let new = incomingBass.high(Pair(incL[j], incR[j]))
                            let sum = new * incGain[j] + Pair(outgL[j], outgR[j]) * outGain[j]
                            outL[j] = sum.x
                            outR[j] = sum.y
                        }
                        for j in preEnd..<midEnd {
                            // Shares summing to one, so in-phase kicks hold through the swap, as fourth powers since the
                            // shelf takes their fourth root and would step off zero
                            let s = Double(ease(Float(chunkFrame + j - swapStart) * invOpen))
                            let (up, down) = ((s * s) * (s * s), ((1 - s) * (1 - s)) * ((1 - s) * (1 - s)))
                            let share = up / (up + down)
                            let new = incomingBass.shelf(Pair(incL[j], incR[j]), bass: share)
                            let old = outgoingBass.shelf(Pair(outgL[j], outgR[j]), bass: down / (up + down))
                            // The low-pass eased in as it warms
                            let washed = old + (wash(old, frame: chunkFrame + j, from: at, step: washStep) - old) * Float(share)
                            let sum = new * incGain[j] + washed * outGain[j]
                            outL[j] = sum.x
                            outR[j] = sum.y
                        }
                        for j in midEnd..<run {
                            let old = outgoingBass.high(Pair(outgL[j], outgR[j]))
                            let sum = Pair(incL[j], incR[j]) * incGain[j] + wash(old, frame: chunkFrame + j, from: at, step: washStep) * outGain[j]
                            outL[j] = sum.x
                            outR[j] = sum.y
                        }
                        start += run
                    }
                }
                incomingBass.flush()
                outgoingBass.flush()
                outgoingFilter.flush()
            }

            /// The outgoing through its low-pass, falling from open as a drop's wash runs from `landing`
            @inline(__always)
            private mutating func wash(_ old: Pair, frame: Int, from landing: Int, step: Float) -> Pair {
                // By the blend's frame, so a split buffer tunes as a whole one
                if frame > landing, frame.isMultiple(of: retuneFrames) {
                    outgoingFilter.tune(hz: sweepOpenHz * exp(sweepLowLogRatio * Double(Float(frame - landing) * step)), rate: rate)
                }
                return outgoingFilter.low(old)
            }

            /// The outgoing's first beat plays whole as the incoming comes in with ducked bass, then repeats a beat
            /// apart, each echo quieter, darker and thinner, rung out by the end. `crossing` crossfades the two over that
            /// many frames instead, bass and all
            mutating func mixEcho(_ slice: MixSlice, crossing: Int? = nil) {
                guard let linePtr = line.baseAddress else { return }
                let invBeat = 1 / Float(beat)
                let invEdge = 1 / edge
                let invCross = crossing.map { 1 / Float(max($0, 1)) }
                let openStart = crossing == nil ? max(beat - Int(edge), 0) : 0
                let openLength = max(min(beat / 4, Int(0.15 * rate)), 1)
                let openEnd = crossing == nil ? min(openStart + openLength, frames) : 0
                let invOpen = 1 / Float(max(openEnd - openStart, 1))
                let lineCount = 2 * beat
                var cursor = (slice.position % beat) * 2
                var start = 0
                while start < slice.count {
                    let end = min(start + Self.vectorChunk, slice.count)
                    for i in start..<end {
                        let frame = slice.position + i
                        var (fadeIn, dry, send): (Float, Float, Float) = (1, 0, 0)
                        if frame < beat {
                            fadeIn = sin(min(max(Float(frame) * invBeat, 0), 1) * quarterTurn)
                            (dry, send) = (1, ease(Float(frame + 1) * invEdge))
                        } else if Float(frame - beat) < edge {
                            // Sent a feedback down, as the repeat it joins is, so the line's own seam is a crossfade
                            dry = ease(1 - Float(frame - beat) * invEdge)
                            send = dry * feedback
                        }
                        if let invCross { (fadeIn, dry) = Automix.equalPower(Float(frame) * invCross) }
                        var new = Self.sample(slice.incoming, i)
                        if frame < openStart {
                            new = incomingBass.high(new)
                        } else if frame < openEnd {
                            let s = ease(Float(frame - openStart) * invOpen)
                            new = incomingBass.shelf(new, bass: Double(sin(s * quarterTurn)))
                        }
                        let left = max(frames - frame, 0)
                        // The line holds the beat at full, so the first repeat is already one feedback down
                        let ring = feedback * (left < beat ? sin(Float(left) * invBeat * quarterTurn) : 1)
                        let echoed = Pair(linePtr[cursor], linePtr[cursor + 1])
                        let outMix: Pair
                        let input: Pair
                        if send != 0 || dry != 0 {
                            let old = Self.sample(slice.outgoing, i)
                            input = Automix.sanitise(old * send + echoed * feedback)
                            outMix = old * dry + echoed * ring
                        } else {
                            input = Automix.sanitise(echoed * feedback)
                            outMix = echoed * ring
                        }
                        let fed = dampLow.step(input)
                        let nextEcho = Automix.sanitise(fed - dampHigh.step(fed))
                        (linePtr[cursor], linePtr[cursor + 1]) = (nextEcho.x, nextEcho.y)
                        cursor += 2
                        if cursor == lineCount { cursor = 0 }
                        let sum = new * (fadeIn * slice.gains.incoming.at(slice.offset + i))
                            + outMix * slice.gains.outgoing.at(slice.offset + i)
                        slice.outLeft[i] = sum.x
                        slice.outRight[i] = sum.y
                    }
                    dampLow.flush()
                    dampHigh.flush()
                    start = end
                }
                incomingBass.flush()
            }
        }
    }

    /// The corner a low-pass is open at, short of Nyquist
    private static func open(_ rate: Double) -> Double {
        min(openHz, 0.45 * rate)
    }
}
