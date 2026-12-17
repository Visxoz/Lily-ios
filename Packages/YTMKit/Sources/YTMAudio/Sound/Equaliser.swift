import Foundation

/// Ten peaking filters in the sound unit, as Windows runs them in the device callback, so a change is heard at
/// once. Gains glide to a new setting, and once flat the filters ring out before resting.
struct Equaliser {
    typealias Gains = EqualiserBands.Gains

    /// The gains set, flat while off.
    var target = Gains(repeating: 0) {
        didSet { resting = false }
    }
    /// The gains the filters are at, gliding toward `target`.
    private(set) var playing = Gains(repeating: 0)
    /// Copied from `EqualiserBands.frequencies` up front, as the render thread may not touch an array.
    private let centres = InlineArray<10, Double> { Double(EqualiserBands.frequencies[$0]) }
    /// The rate the filters were made for.
    private var rate = 0.0
    /// Every band's filter, so the memory keeps its layout as gains change.
    private(set) var filters = InlineArray<10, EqualiserBands.Peak>(repeating: EqualiserBands.Peak(centre: 0, gain: 0, rate: 0))
    /// Each band's z1 and z2, one lane per ear so they can run together
    private(set) var memory = InlineArray<20, SIMD2<Float>>(repeating: .zero)
    /// Lowers the whole signal by the combined boost's peak, so the bands cannot push the music past full scale.
    private(set) var preamp: Float = 1
    /// Frames the filters still run once glided to flat, so what rings in their memory dies away rather than
    /// being cut off with a click.
    private var ringing = 0
    private var resting = true

    /// Silence can still move the gains or bring out a filter's tail.
    var settledOnSilence: Bool {
        if resting { return true }
        for band in playing.indices where playing[band] != target[band] { return false }
        for index in memory.indices where memory[index] != .zero { return false }
        return true
    }

    /// Glided to flat, or never moved from it.
    private var isFlat: Bool {
        for band in playing.indices where playing[band] != 0 || target[band] != 0 {
            return false
        }
        return true
    }

    func filters(for gains: Gains, rate: Double) -> InlineArray<10, EqualiserBands.Peak> {
        InlineArray { EqualiserBands.Peak(centre: centres[$0], gain: gains[$0], rate: rate) }
    }

    mutating func process(_ left: UnsafeMutableBufferPointer<Float>, _ right: UnsafeMutableBufferPointer<Float>, rate: Double) {
        guard !resting else { return }
        // Clear the tail once, resuming with stale music in the filters would thump
        if ringing == 0 && isFlat || rate == 0 {
            memory = InlineArray(repeating: .zero)
            resting = rate != 0
            return
        }
        if rate != self.rate {
            filters = filters(for: playing, rate: rate)
            preamp = EqualiserBands.preamp(for: filters, rate: rate)
            self.rate = rate
        }
        let frames = min(left.count, right.count)
        let start = playing
        let perFrame = EqualiserBands.glide / Float(rate)
        // Frames until every band arrives, in whole blocks.
        var gliding = 0
        var furthest: Float = 0
        for band in start.indices {
            furthest = max(furthest, abs(start[band] - target[band]))
        }
        if furthest > 0 {
            let block = EqualiserBands.block
            gliding = min((Int((furthest / perFrame).rounded(.up)) + block - 1) / block * block, frames)
        }
        var (ratio, endPreamp): (Float, Float) = (1, preamp)
        if gliding > 0 {
            let end = Self.toward(start, target, by: perFrame * Float(gliding))
            endPreamp = EqualiserBands.preamp(for: filters(for: end, rate: rate), rate: rate)
            // A steady ratio moves the preamp evenly in dB, as the gains move.
            ratio = pow(endPreamp / preamp, 1 / Float(gliding))
        }
        var first = 0
        if let l = left.baseAddress, let r = right.baseAddress {
            while first < gliding {
                let last = min(first + EqualiserBands.block, gliding)
                let gains = Self.toward(start, target, by: perFrame * Float(last))
                for band in gains.indices where gains[band] != playing[band] {
                    filters[band] = EqualiserBands.Peak(centre: centres[band], gain: gains[band], rate: rate)
                }
                playing = gains
                filter(l, r, in: first..<last, step: ratio)
                first = last
            }
            if first < frames { filter(l, r, in: first..<frames, step: 1) }
        }
        // Exactly, past the ramp's rounding.
        preamp = endPreamp
        // A tenth of a second takes even a full-scale bass note's ringing down to about -60 dB.
        ringing = isFlat ? max(ringing - (frames - gliding), 0) : Int(rate) / 10
        for index in memory.indices {
            let pair = memory[index]
            memory[index] = SIMD2(pair.x.flushed, pair.y.flushed)
        }
    }

    /// Transposed direct form II, b1 matches a1 in every band
    private struct Stage<Frame: SIMD> where Frame.Scalar == Float {
        var b0: Frame = .zero
        var b2: Frame = .zero
        var a1: Frame = .zero
        var a2: Frame = .zero
        var z1: Frame = .zero
        var z2: Frame = .zero

        @inline(__always) mutating func run(_ x: Frame) -> Frame {
            let y = b0 * x + z1
            z1 = a1 * (x - y) + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    private typealias Pairs = InlineArray<5, Stage<SIMD4<Float>>>

    private mutating func filter(
        _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, in range: Range<Int>, step: Float
    ) {
        var slots = InlineArray<10, Int>(repeating: 0)
        var count = 0
        for band in filters.indices {
            let z = band * 2
            // A flat band still rings after a change, both ears need to go quiet
            if playing[band] != 0 || memory[z] != .zero || memory[z + 1] != .zero {
                slots[count] = band
                count += 1
            }
        }
        // Five pairs pay off once there are more than five live bands and the glide has finished
        if step == 1, count > Pairs.count, range.count > EqualiserBands.block {
            paired(left, right, in: range)
            return
        }
        // Pack the bands in signal order so the inner loop just walks the live ones
        var stages = InlineArray<10, Stage<SIMD2<Float>>>(repeating: Stage())
        for i in 0..<count {
            let band = slots[i]
            let f = filters[band]
            let z = band * 2
            stages[i] = Stage(
                b0: .init(repeating: f.b0), b2: .init(repeating: f.b2), a1: .init(repeating: f.a1), a2: .init(repeating: f.a2),
                z1: memory[z], z2: memory[z + 1]
            )
        }
        if step == 1 {
            let gain = preamp
            for frame in range {
                var x = SIMD2(left[frame], right[frame])
                for index in 0..<count { x = stages[index].run(x) }
                left[frame] = x.x * gain
                right[frame] = x.y * gain
            }
        } else {
            var gain = preamp
            for frame in range {
                var x = SIMD2(left[frame], right[frame])
                for index in 0..<count { x = stages[index].run(x) }
                gain *= step
                left[frame] = x.x * gain
                right[frame] = x.y * gain
            }
            preamp = gain
        }
        for index in 0..<count {
            let z = slots[index] * 2
            memory[z] = stages[index].z1
            memory[z + 1] = stages[index].z2
        }
    }

    // The first five bands take this frame while the last five finish the previous one
    private mutating func paired(
        _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, in range: Range<Int>
    ) {
        let first = range.lowerBound
        var stages = Pairs(repeating: Stage())
        var x = SIMD4(left[first], right[first], 0, 0)
        for i in stages.indices {
            let (a, b) = (filters[i], filters[i + Pairs.count])
            let z = 2 * i
            let later = z + 2 * Pairs.count
            var stage = Stage<SIMD4<Float>>(
                b0: SIMD4(a.b0, a.b0, b.b0, b.b0), b2: SIMD4(a.b2, a.b2, b.b2, b.b2),
                a1: SIMD4(a.a1, a.a1, b.a1, b.a1), a2: SIMD4(a.a2, a.a2, b.a2, b.a2),
                z1: SIMD4(memory[z].x, memory[z].y, 0, 0), z2: SIMD4(memory[z + 1].x, memory[z + 1].y, 0, 0)
            )
            x = stage.run(x)
            // The second half starts a frame later
            stage.z1 = SIMD4(stage.z1.x, stage.z1.y, memory[later].x, memory[later].y)
            stage.z2 = SIMD4(stage.z2.x, stage.z2.y, memory[later + 1].x, memory[later + 1].y)
            stages[i] = stage
        }

        let gain = preamp
        for frame in (first + 1)..<range.upperBound {
            x = SIMD4(left[frame], right[frame], x.x, x.y)
            for i in stages.indices { x = stages[i].run(x) }
            left[frame - 1] = x.z * gain
            right[frame - 1] = x.w * gain
        }

        // Finish the last frame now so the split adds no delay
        x = SIMD4(0, 0, x.x, x.y)
        for i in stages.indices {
            let z = 2 * i
            let later = z + 2 * Pairs.count
            var stage = stages[i]
            memory[z] = SIMD2(stage.z1.x, stage.z1.y)
            memory[z + 1] = SIMD2(stage.z2.x, stage.z2.y)
            x = stage.run(x)
            memory[later] = SIMD2(stage.z1.z, stage.z1.w)
            memory[later + 1] = SIMD2(stage.z2.z, stage.z2.w)
        }
        left[range.upperBound - 1] = x.z * gain
        right[range.upperBound - 1] = x.w * gain
    }

    /// Each gain moved up to `by` dB toward its target, landing on it exactly.
    private static func toward(_ from: Gains, _ to: Gains, by: Float) -> Gains {
        Gains { band in
            let gap = to[band] - from[band]
            return abs(gap) <= by ? to[band] : from[band] + (gap < 0 ? -by : by)
        }
    }
}

extension Float {
    /// Filter memory this small is flushed, as denormal floats would slow every sample once the music goes quiet;
    /// a filter that blew up anyway is put back at rest rather than left sending infinities to the device.
    var flushed: Float { abs(self) < 1e-20 || !isFinite ? 0 : self }
}
