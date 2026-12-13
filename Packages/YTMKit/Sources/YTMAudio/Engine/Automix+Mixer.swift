import Foundation

/// Mixes a planned blend, its filters and echoes
extension Automix {
    /// How much of each echo feeds the next
    private static let feedback: Float = 0.45
    /// How long the beat sent to the echo crossfades into its own start, in seconds, shorter ticks
    private static let edgeSeconds = 0.01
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
    private static let skew: Float = 0.6
    /// Most the shelf lifts a deck's lows to undo its fade, +12 dB, so a fade near silence doesn't blow up
    private static let maxBassLift: Float = 4
    /// Filter memory below this is flushed, as denormal floats are slow
    private static let denormal: Float = 1e-20
    /// Damping factor `1 / Q` for a 2nd-order Butterworth stage, cascaded for 24 dB an octave without resonant ringing
    private static let butterworthK = 2.0.squareRoot()
    /// A frame's two channels, so each sum and gain is one expression for both
    private typealias Pair = SIMD2<Float>
    private typealias DoublePair = SIMD2<Double>

    /// Two one-pole low-passes in series over two lanes, vectorising stereo echo damping and meter bass/high bands
    struct Lows {
        let coefficient: SIMD2<Float>
        var a: SIMD2<Float> = .zero
        var b: SIMD2<Float> = .zero

        private static func pole(hz: Double, rate: Double) -> Float {
            1 - exp(-4 * quarterTurn * Float(hz) / Float(rate))
        }

        init(hz: Double, rate: Double) {
            coefficient = SIMD2<Float>(repeating: Self.pole(hz: hz, rate: rate))
        }

        init(hz: (Double, Double), rate: Double) {
            coefficient = SIMD2<Float>(Self.pole(hz: hz.0, rate: rate), Self.pole(hz: hz.1, rate: rate))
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
            let zero = (pointwiseMax(a, -a) .< limit) .& (pointwiseMax(b, -b) .< limit)
            a.replace(with: 0, where: zero)
            b.replace(with: 0, where: zero)
        }

        @inline(__always)
        mutating func run(_ x: SIMD2<Float>) -> SIMD2<Float> {
            let out = step(x)
            flush()
            return out
        }
    }

    /// From Double, as `Float.pi` rounds down where Rust's rounds to nearest
    private static let quarterTurn = Float(Double.pi / 2)

    /// Equal-power curves in and out at `t` through a blend, keeping the loudness steady where linear ones dip
    /// midway
    static func equalPower(_ t: Float) -> (rise: Float, fall: Float) {
        let angle = min(max(t, 0), 1) * quarterTurn
        return (sin(angle), max(cos(angle), 0))
    }

    /// A plain fade's curves at `t` along `curve`; the branch is the same every frame, so it predicts free
    @inline(__always)
    static func faded(_ curve: FadeCurve, _ t: Float) -> (rise: Float, fall: Float) {
        switch curve {
        case .equalPower:
            return equalPower(t)
        case .linear:
            let t = min(max(t, 0), 1)
            return (t, 1 - t)
        case .smooth:
            let s = ease(t)
            return (s, 1 - s)
        }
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
            let limit = DoublePair(repeating: Double(denormal))
            let flush = (pointwiseMax(z0, -z0) .< limit) .& (pointwiseMax(z1, -z1) .< limit)
            z0.replace(with: 0, where: flush)
            z1.replace(with: 0, where: flush)
            return (v1, v2)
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

        @inline(__always)
        mutating func low(_ x: Pair) -> Pair {
            let s1 = stage.stepLow(DoublePair(Double(x.x), Double(x.y)), &z0a, &z1a)
            let s2 = stage.stepLow(s1, &z0b, &z1b)
            return Pair(Float(s2.x), Float(s2.y))
        }

        /// Cascaded Butterworth low-shelf, yielding exact `|H| = (w^4 + bass w0^4) / (w^4 + w0^4)` with zero retuning
        @inline(__always)
        mutating func shelf(_ x: Pair, bass: Double) -> Pair {
            let gain = max(bass, 0).squareRoot()
            let bandGain = gain.squareRoot() * butterworthK
            let s1 = stage.stepShelf(DoublePair(Double(x.x), Double(x.y)), gain: gain, bandGain: bandGain, &z0a, &z1a)
            let s2 = stage.stepShelf(s1, gain: gain, bandGain: bandGain, &z0b, &z1b)
            return Pair(Float(s2.x), Float(s2.y))
        }
    }

    /// Mixes a blend in its style, a class so its filters and echoes carry on from one buffer to the next
    final class Mixer {
        private var state: State

        init(frames: Int, style: Style, rate: Double) {
            let beat = if case .echo(let beat) = style { max(beat, 1) } else { 0 }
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
            let outLeft = out[0] + offset
            let outRight = out[1] + offset
            switch state.style {
            case .blend(let trade):
                state.mixBlend(incoming: incoming, outgoing: outgoing, gains: gains, count: count, at: position, offset: offset, outLeft: outLeft, outRight: outRight, trade: trade)
            case .sweep(let skewed):
                state.mixSweep(incoming: incoming, outgoing: outgoing, gains: gains, count: count, at: position, offset: offset, outLeft: outLeft, outRight: outRight, skewed: skewed)
            case .echo:
                state.mixEcho(incoming: incoming, outgoing: outgoing, gains: gains, count: count, at: position, offset: offset, outLeft: outLeft, outRight: outRight)
            case .fade(let curve):
                state.mixFade(incoming: incoming, outgoing: outgoing, gains: gains, count: count, at: position, offset: offset, outLeft: outLeft, outRight: outRight, curve: curve)
            }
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
                let outgoingHz = if case .sweep = style { sweepOpenHz } else { bassHz }
                incomingBass = Filter4(hz: bassHz, rate: rate)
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

            /// Equal-power crossfade with a fixed-160 Hz 24 dB/oct Butterworth low-shelf bass trade, the deck holding the
            /// bass keeping it whole like a DJ with both faders up
            mutating func mixBlend(
                incoming: Crossfade.Channels?,
                outgoing: Crossfade.Channels?,
                gains: (incoming: Crossfade.Ramp, outgoing: Crossfade.Ramp),
                count: Int,
                at position: Int,
                offset: Int,
                outLeft: UnsafeMutablePointer<Float>,
                outRight: UnsafeMutablePointer<Float>,
                trade: (at: Int, length: Int)?
            ) {
                if let trade {
                    let length = max(trade.length, 1)
                    let invLength = 1 / Float(length)
                    let end = trade.at + length
                    for i in 0..<count {
                        let frame = position + i
                        let fade = equalPower(Float(frame) * step)
                        var new = Self.sample(incoming, i)
                        var old = Self.sample(outgoing, i)
                        if frame < trade.at {
                            new = incomingBass.shelf(new, bass: 0)
                            old = outgoingFilter.shelf(old, bass: Double(Self.lift(fade.fall)))
                        } else if frame < end {
                            // Linear, so in-phase kicks still sum to one through the swap
                            let s = ease(Float(frame - trade.at) * invLength)
                            new = incomingBass.shelf(new, bass: Double(s * Self.lift(fade.rise)))
                            old = outgoingFilter.shelf(old, bass: Double((1 - s) * Self.lift(fade.fall)))
                        } else {
                            new = incomingBass.shelf(new, bass: Double(Self.lift(fade.rise)))
                            old = outgoingFilter.shelf(old, bass: 0)
                        }
                        let sum = new * (fade.rise * gains.incoming.at(offset + i)) + old * (fade.fall * gains.outgoing.at(offset + i))
                        outLeft[i] = sum.x
                        outRight[i] = sum.y
                    }
                } else {
                    mixFade(incoming: incoming, outgoing: outgoing, gains: gains, count: count, at: position, offset: offset, outLeft: outLeft, outRight: outRight, curve: .equalPower)
                }
            }

            /// A plain crossfade along `curve`, nothing filtered
            mutating func mixFade(
                incoming: Crossfade.Channels?,
                outgoing: Crossfade.Channels?,
                gains: (incoming: Crossfade.Ramp, outgoing: Crossfade.Ramp),
                count: Int,
                at position: Int,
                offset: Int,
                outLeft: UnsafeMutablePointer<Float>,
                outRight: UnsafeMutablePointer<Float>,
                curve: FadeCurve
            ) {
                for i in 0..<count {
                    let fade = faded(curve, Float(position + i) * step)
                    let new = Self.sample(incoming, i)
                    let old = Self.sample(outgoing, i)
                    let sum = new * (fade.rise * gains.incoming.at(offset + i)) + old * (fade.fall * gains.outgoing.at(offset + i))
                    outLeft[i] = sum.x
                    outRight[i] = sum.y
                }
            }

            /// The outgoing item's low-pass falls from open as the incoming's high-pass opens, skewed sweeps shift both
            /// onto the audible overlap
            mutating func mixSweep(
                incoming: Crossfade.Channels?,
                outgoing: Crossfade.Channels?,
                gains: (incoming: Crossfade.Ramp, outgoing: Crossfade.Ramp),
                count: Int,
                at position: Int,
                offset: Int,
                outLeft: UnsafeMutablePointer<Float>,
                outRight: UnsafeMutablePointer<Float>,
                skewed: Bool
            ) {
                let inStart: Float = skewed ? 1 - skew : 0
                let inSpan: Float = skewed ? skew * openBy : openBy
                let inEnd = inStart + inSpan
                let invInSpan = 1 / inSpan
                let invSkew = 1 / skew
                let invOverlap = 1 / (2 * skew - 1)
                let entry = min(edge, Float(frames) * dryTail)
                let invEntry = 1 / max(entry, 1)
                for i in 0..<count {
                    let frame = position + i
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
                        let new = Self.sample(incoming, i)
                        let u = (t - inStart) * invInSpan
                        heard = blendDryTail(incomingSweep.run(new), dry: new, progress: u) * fade.rise
                    } else {
                        heard = Self.sample(incoming, i) * fade.rise
                    }
                    let fadingOut: Pair
                    if fading {
                        let old = Self.sample(outgoing, i)
                        let low = outgoingFilter.low(old)
                        // Crossfade in from dry while the cold low-pass warms up at open cutoff so frame 0 never clicks
                        let shaped = Float(frame) < entry ? old + (low - old) * ease(Float(frame) * invEntry) : low
                        fadingOut = shaped * fade.fall
                    } else {
                        fadingOut = .zero
                    }
                    let sum = heard * gains.incoming.at(offset + i) + fadingOut * gains.outgoing.at(offset + i)
                    outLeft[i] = sum.x
                    outRight[i] = sum.y
                }
            }

            /// The outgoing's first beat plays whole as the incoming comes in with ducked bass, then repeats a beat
            /// apart, each echo quieter, darker and thinner, rung out by the end
            mutating func mixEcho(
                incoming: Crossfade.Channels?,
                outgoing: Crossfade.Channels?,
                gains: (incoming: Crossfade.Ramp, outgoing: Crossfade.Ramp),
                count: Int,
                at position: Int,
                offset: Int,
                outLeft: UnsafeMutablePointer<Float>,
                outRight: UnsafeMutablePointer<Float>
            ) {
                let invBeat = 1 / Float(beat)
                let invEdge = 1 / edge
                let openStart = max(beat - Int(edge), 0)
                let openLength = max(min(beat / 4, Int(0.15 * rate)), 1)
                let openEnd = min(openStart + openLength, frames)
                let invOpen = 1 / Float(max(openEnd - openStart, 1))
                let lineCount = 2 * beat
                var cursor = (position % beat) * 2
                for i in 0..<count {
                    let frame = position + i
                    var (fadeIn, dry, send): (Float, Float, Float) = (1, 0, 0)
                    if frame < beat {
                        fadeIn = sin(min(max(Float(frame) * invBeat, 0), 1) * quarterTurn)
                        (dry, send) = (1, ease(Float(frame + 1) * invEdge))
                    } else if Float(frame - beat) < edge {
                        // Sent a feedback down, as the repeat it joins is, so the line's own seam is a crossfade
                        dry = ease(1 - Float(frame - beat) * invEdge)
                        send = dry * feedback
                    }
                    var new = Self.sample(incoming, i)
                    if frame < openStart {
                        new = incomingBass.shelf(new, bass: 0)
                    } else if frame < openEnd {
                        let s = ease(Float(frame - openStart) * invOpen)
                        new = incomingBass.shelf(new, bass: Double(sin(s * quarterTurn)))
                    }
                    let old = Self.sample(outgoing, i)
                    let left = max(frames - frame, 0)
                    // The line holds the beat at full, so the first repeat is already one feedback down
                    let ring = feedback * (left < beat ? sin(Float(left) * invBeat * quarterTurn) : 1)
                    let echoed = Pair(line[cursor], line[cursor + 1])
                    let fed = dampLow.run(old * send + echoed * feedback)
                    let nextEcho = fed - dampHigh.run(fed)
                    (line[cursor], line[cursor + 1]) = (nextEcho.x, nextEcho.y)
                    cursor += 2
                    if cursor == lineCount { cursor = 0 }
                    let sum = new * (fadeIn * gains.incoming.at(offset + i)) + (old * dry + echoed * ring) * gains.outgoing.at(offset + i)
                    outLeft[i] = sum.x
                    outRight[i] = sum.y
                }
            }
        }
    }

    /// The corner a low-pass is open at, short of Nyquist
    private static func open(_ rate: Double) -> Double {
        min(openHz, 0.45 * rate)
    }
}
