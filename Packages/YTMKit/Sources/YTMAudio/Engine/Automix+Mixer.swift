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
    private static let openedHz = 30.0
    /// How far into the blend the incoming item is open, and how long each side's filter takes to come in or go out,
    /// as shares of it
    static let openBy: Float = 0.6
    private static let filteredBy: Float = 0.25
    /// How often a sweep's filters are retuned, in frames
    private static let retuneFrames = 32
    /// Where skewed curves have the outgoing item out and the incoming in from, as a share of the blend, so two voices
    /// barely overlap, equal power between 0.4 and 0.6
    private static let skew: Float = 0.6
    /// How long before the trade the outgoing item's cut starts, so it has settled
    private static let warmSeconds = 0.02
    /// Filter memory below this is flushed, as denormal floats are slow
    private static let denormal: Float = 1e-20

    /// Two one-pole low-passes in series, the bass's loudness, for kicks, what the highs are split from, and an
    /// echo's damping
    struct Lows {
        let coefficient: Float
        var a: Float = 0
        var b: Float = 0

        init(hz: Double, rate: Double) {
            coefficient = 1 - exp(-4 * quarterTurn * Float(hz) / Float(rate))
        }

        mutating func run(_ x: Float) -> Float {
            a += coefficient * (x - a)
            b += coefficient * (a - b)
            if abs(a) < denormal, abs(b) < denormal { (a, b) = (0, 0) }
            return b
        }
    }

    /// From Double, as `Float.pi` rounds down where Rust's rounds to nearest
    private static let quarterTurn = Float(Double.pi / 2)

    /// Equal-power curves in and out at `t` through a blend, keeping the loudness steady where linear ones dip
    /// midway
    static func equalPower(_ t: Float) -> (rise: Float, fall: Float) {
        let angle = t * quarterTurn
        return (sin(angle), cos(angle))
    }

    /// Eased from 0 to 1, so a change neither clicks nor lingers
    private static func ease(_ s: Float) -> Float {
        let s = min(max(s, 0), 1)
        return s * s * (3 - 2 * s)
    }

    /// A biquad's coefficients from RBJ's cookbook, Butterworth, b2 is b0 either way
    private struct Coefficients {
        enum Pass {
            case low
            case high
        }

        let b0: Double
        let b1: Double
        let a1: Double
        let a2: Double

        init(_ pass: Pass, hz: Double, rate: Double) {
            let angle = 2 * .pi * hz / rate
            let (sine, cosine) = (sin(angle), cos(angle))
            let alpha = sine * 0.5.squareRoot()
            let a0 = 1 + alpha
            // b1 is twice b0, negated for a high-pass
            let gain = pass == .low ? 1 - cosine : 1 + cosine
            b0 = gain / 2 / a0
            b1 = (pass == .low ? gain : -gain) / a0
            a1 = -2 * cosine / a0
            a2 = (1 - alpha) / a0
        }
    }

    /// Two biquads in series, 24 dB an octave, so as a high-pass at `bassHz` a kick an octave down is 24 dB under, in
    /// Double as so low a corner is unsteady in Float, retuning keeps the memory so a sweep runs smoothly
    private struct Cut {
        var coefficients: Coefficients
        /// Each stage's transposed direct form II memory
        private var first = (0.0, 0.0)
        private var second = (0.0, 0.0)

        init(_ pass: Coefficients.Pass, hz: Double, rate: Double) {
            coefficients = Coefficients(pass, hz: hz, rate: rate)
        }

        mutating func run(_ input: Float) -> Float {
            let c = coefficients
            func stage(_ x: Double, _ z: inout (Double, Double)) -> Double {
                let y = c.b0 * x + z.0
                z = (c.b1 * x - c.a1 * y + z.1, c.b0 * x - c.a2 * y)
                return y
            }
            let output = stage(stage(Double(input), &first), &second)
            // On the memory, as a high-pass's output nears 0 under a steady input while its memory doesn't
            if max(abs(first.0), abs(first.1), abs(second.0), abs(second.1)) < Double(denormal) {
                (first, second) = ((0, 0), (0, 0))
            }
            return Float(output)
        }
    }

    /// Mixes a blend in its style, a class so its filters and echoes carry on from one buffer to the next
    final class Mixer {
        private var state: State

        init(frames: Int, style: Style, rate: Double) {
            let beat = if case .echo(let beat) = style { max(beat, 1) } else { 0 }
            let line = UnsafeMutableBufferPointer<Float>.allocate(capacity: 2 * beat)
            line.initialize(repeating: 0)
            state = State(frames: frames, style: style, rate: rate, beat: beat, line: line)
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
            // A local copy, so the loop's filter state needs no exclusivity checks
            var state = state
            defer { self.state = state }
            for frame in 0..<count {
                let new = incoming.map { Pair($0.left[frame], $0.right[frame]) } ?? .zero
                let old = outgoing.map { Pair($0.left[frame], $0.right[frame]) } ?? .zero
                let (heard, fading) = state.mix(new, old, at: position + frame)
                let sum = heard * gains.incoming.at(offset + frame) + fading * gains.outgoing.at(offset + frame)
                out[0][offset + frame] = sum.x
                out[1][offset + frame] = sum.y
            }
        }

        /// A frame's two channels, so each sum and gain is one expression for both
        private typealias Pair = SIMD2<Float>

        /// Each style's filters, a channel each, the incoming item's bass cut or high-pass, the outgoing's bass cut or
        /// low-pass, and the echo's damping
        private struct State {
            let frames: Int
            let style: Style
            let rate: Double
            /// `1 / frames`, so a frame's place in the blend is a multiply
            let step: Float
            /// Where the outgoing item's bass cut starts, so it has settled by the trade
            let warm: Int
            /// Frames the beat's tail crossfades into its own start over, so its repeats don't click
            let edge: Float
            /// The echo's beat, which `line` holds interleaved
            let beat: Int
            /// The echo's delay line, a beat long, empty for other styles, the mixer frees it
            let line: UnsafeMutableBufferPointer<Float>
            var incoming: (Cut, Cut)
            var outgoing: (Cut, Cut)
            var damp: ((Lows, Lows), (Lows, Lows))

            init(frames: Int, style: Style, rate: Double, beat: Int, line: UnsafeMutableBufferPointer<Float>) {
                self.frames = frames
                self.style = style
                self.rate = rate
                self.beat = beat
                self.line = line
                step = 1 / Float(max(frames, 1))
                let (newPass, newHz, oldPass, oldHz): (Coefficients.Pass, Double, Coefficients.Pass, Double)
                switch style {
                case .sweep: (newPass, newHz, oldPass, oldHz) = (.high, sweepFromHz, .low, Automix.open(rate))
                case .blend, .echo: (newPass, newHz, oldPass, oldHz) = (.high, bassHz, .high, bassHz)
                }
                let (new, old) = (Cut(newPass, hz: newHz, rate: rate), Cut(oldPass, hz: oldHz, rate: rate))
                (incoming, outgoing) = ((new, new), (old, old))
                warm = if case .blend(let trade?) = style { max(trade.at - Int(warmSeconds * rate), 0) } else { 0 }
                edge = max(Float(edgeSeconds * rate), 1)
                let echo = (Lows(hz: echoLowHz, rate: rate), Lows(hz: echoHighHz, rate: rate))
                damp = (echo, echo)
            }

            /// The incoming item's sample faded in and the outgoing's faded out, at the blend's frame `frame`
            mutating func mix(_ new: Pair, _ old: Pair, at frame: Int) -> (Pair, Pair) {
                let t = Float(frame) * step
                switch style {
                case .blend(let trade):
                    let fade = equalPower(t)
                    var (new, old) = (new, old)
                    if let trade {
                        let s = ease(Float(max(frame - trade.at, 0)) / Float(trade.length))
                        // Once traded, the incoming's cut is never heard again, nor the outgoing's before the trade
                        if frame < trade.at + trade.length {
                            let cut = Self.run(&incoming, new)
                            new = cut + (new - cut) * s
                        }
                        if frame >= warm {
                            let cut = Self.run(&outgoing, old)
                            old = old + (cut - old) * s
                        }
                    }
                    return (new * fade.rise, old * fade.fall)
                case .sweep(let skewed):
                    return sweep(new, old, at: frame, t, skewed: skewed)
                case .echo:
                    return echo(new, old, at: frame)
                }
            }

            /// The outgoing item's low-pass falls from open as the incoming's high-pass opens, each starts or ends
            /// dry, where its filter is open, so nothing steps, and the incoming ends whole
            private mutating func sweep(_ new: Pair, _ old: Pair, at frame: Int, _ t: Float, skewed: Bool) -> (Pair, Pair) {
                // Once open, the incoming's high-pass is never run again, nor the outgoing's low-pass once a skewed
                // fade has it out
                let opening = t < openBy
                let fading = !skewed || t < skew
                // By the blend's frame, so a split buffer tunes as a whole one
                if frame.isMultiple(of: retuneFrames) {
                    let glide = { (from: Double, to: Double, t: Float) in from * pow(to / from, Double(t)) }
                    if fading {
                        let low = Coefficients(.low, hz: glide(Automix.open(rate), sweepToHz, t), rate: rate)
                        (outgoing.0.coefficients, outgoing.1.coefficients) = (low, low)
                    }
                    if opening {
                        let high = Coefficients(.high, hz: glide(sweepFromHz, openedHz, t / openBy), rate: rate)
                        (incoming.0.coefficients, incoming.1.coefficients) = (high, high)
                    }
                }
                // Skewed, both curves run over the overlap alone, so the power holds
                let fade = equalPower(skewed ? min(max((t - (1 - skew)) / (2 * skew - 1), 0), 1) : t)
                var new = new
                if opening {
                    let dry = ease((t - (openBy - filteredBy)) / filteredBy)
                    let high = Self.run(&incoming, new)
                    new = high + (new - high) * dry
                }
                let heard = new * fade.rise
                guard fading else { return (heard, .zero) }
                let filtered = ease(t / filteredBy)
                let low = Self.run(&outgoing, old)
                return (heard, (old + (low - old) * filtered) * fade.fall)
            }

            /// The outgoing's first beat plays whole as the incoming comes in, then repeats a beat apart, each echo quieter,
            /// darker and thinner, rung out by the end, its tail past the beat fades under each repeat's start
            private mutating func echo(_ new: Pair, _ old: Pair, at frame: Int) -> (Pair, Pair) {
                var (fadeIn, dry, send): (Float, Float, Float) = (1, 0, 0)
                if frame < beat {
                    fadeIn = equalPower(Float(frame) / Float(beat)).rise
                    (dry, send) = (1, ease(Float(frame + 1) / edge))
                } else if Float(frame - beat) < edge {
                    // Sent a feedback down, as the repeat it joins is, so the line's own seam is a crossfade
                    dry = ease(1 - Float(frame - beat) / edge)
                    send = dry * feedback
                }
                let left = max(frames - frame, 0)
                // The line holds the beat at full, so the first repeat is already one feedback down
                let ring = feedback * (left < beat ? sin(Float(left) / Float(beat) * quarterTurn) : 1)
                let at = frame % beat * 2
                let echoed = Pair(line[at], line[at + 1])
                func repeated(_ old: Float, _ echo: Float, _ damp: inout (Lows, Lows)) -> Float {
                    let fed = damp.0.run(old * send + feedback * echo)
                    return fed - damp.1.run(fed)
                }
                (line[at], line[at + 1]) = (repeated(old.x, echoed.x, &damp.0), repeated(old.y, echoed.y, &damp.1))
                return (new * fadeIn, old * dry + echoed * ring)
            }

            /// Each channel through its own filter
            private static func run(_ cuts: inout (Cut, Cut), _ x: Pair) -> Pair {
                Pair(cuts.0.run(x.x), cuts.1.run(x.y))
            }
        }
    }

    /// The corner a low-pass is open at, short of Nyquist
    private static func open(_ rate: Double) -> Double {
        min(openHz, 0.45 * rate)
    }
}
