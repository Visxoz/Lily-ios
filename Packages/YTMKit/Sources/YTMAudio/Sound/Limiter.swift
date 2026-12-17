import Accelerate
import Foundation
import simd

/// Lookahead peak limiter, last in the sound unit, seeing a peak 2 ms early so it eases gain down rather than
/// stepping it, playing everything a constant `delay(rate:)` frames late
struct Limiter {
    /// -1 dBFS, a little headroom for the device's own resampling.
    static let ceiling: Float = 0.891_250_9
    static let lookaheadSeconds = 0.002
    /// Time constant of the gain coming back up after a peak.
    static let releaseSeconds = 0.1
    /// Released towards a touch past 1, so it lands exactly on 1 rather than creeping up on it forever.
    static let releaseTarget: Float = 1.001

    private struct Low {
        var frame: UInt32
        var want: Float
    }

    private struct Envelope {
        var sum = 0.0
        var sincePeak = 0
        var at = 0
        var release: Float = 1

        @inline(__always) mutating func next(
            _ lowest: Float, coef: Float, history: UnsafeMutablePointer<Float>, window: Int, inverse: Double
        ) -> Float {
            // Down at once to the window's lowest, back up over `releaseSeconds`
            release = min(release + (Limiter.releaseTarget - release) * coef, lowest)
            sincePeak = release < 1 ? 0 : sincePeak + 1
            // The average reaches each peak's gain just as it leaves the delay
            sum += Double(release) - Double(history[at])
            history[at] = release
            at = Limiter.wrap(at + 1, window)
            if sincePeak >= window {
                sum = Double(window)
                return 1
            }
            return Float(sum * inverse)
        }
    }

    private var rate = 0.0
    private var coef: Float = 0
    private var held = 0
    /// One block holding left ring, right ring and a scratch slice of `held` frames each
    private var storage = UnsafeMutableBufferPointer<Float>(start: nil, count: 0)
    private var ringLeft: UnsafeMutablePointer<Float>?
    private var ringRight: UnsafeMutablePointer<Float>?
    private var scratch: UnsafeMutablePointer<Float>?
    /// Each window frame's gain after release, averaged for a smooth attack
    private var gains = UnsafeMutableBufferPointer<Float>(start: nil, count: 0)
    /// Rising (frame, wanted gain) pairs, the front is the window's lowest
    private var lows = UnsafeMutableBufferPointer<Low>(start: nil, count: 0)
    private var envelope = Envelope()
    var sum: Double { envelope.sum }
    var sincePeak: Int { envelope.sincePeak }
    private var lowHead = 0
    private var lowCount = 0
    private var ringAt = 0
    private var frame: UInt32 = 0

    var settledOnSilence: Bool {
        guard lowCount == 0, sincePeak >= gains.count else { return false }
        guard held > 0, let rL = ringLeft, let rR = ringRight else { return true }
        let rawL = UnsafeRawPointer(rL)
        let rawR = UnsafeRawPointer(rR)
        var i = 0
        while i + 4 <= held {
            let vL = rawL.loadUnaligned(fromByteOffset: i &* 4, as: SIMD4<Float>.self)
            let vR = rawR.loadUnaligned(fromByteOffset: i &* 4, as: SIMD4<Float>.self)
            if any((vL .!= 0) .| (vR .!= 0)) { return false }
            i += 4
        }
        while i < held {
            if rL[i] != 0 || rR[i] != 0 { return false }
            i += 1
        }
        return true
    }

    /// Frames each sample is held back at `rate`, one short of the lookahead window.
    static func delay(rate: Double) -> Int {
        max(Int((lookaheadSeconds * rate).rounded()), 1) - 1
    }

    /// Sized for the output's rate while it isn't rendering, so the render thread never allocates, and cleared
    mutating func prepare(rate: Double) {
        if rate != self.rate {
            deallocate()
            let window = Self.delay(rate: rate) + 1
            let delay = window - 1
            self.rate = rate
            held = delay
            if delay > 0 {
                storage = .allocate(capacity: 3 * delay)
                ringLeft = storage.baseAddress
                ringRight = storage.baseAddress.map { $0 + delay }
                scratch = storage.baseAddress.map { $0 + 2 * delay }
            } else {
                storage = UnsafeMutableBufferPointer(start: nil, count: 0)
                (ringLeft, ringRight, scratch) = (nil, nil, nil)
            }
            gains = .allocate(capacity: window)
            lows = .allocate(capacity: window)
            coef = 1 - exp(-1 / Float(Self.releaseSeconds * max(rate, 1)))
        }
        if held > 0 {
            storage.update(repeating: 0)
        }
        (ringAt, lowHead) = (0, 0)
        resetGain()
    }

    func deallocate() {
        storage.deallocate()
        gains.deallocate()
        lows.deallocate()
    }

    /// For a seek or load, fading out what's held back over the delay at its current gain, then starting un-limited
    mutating func cut() {
        guard held > 0, let rL = ringLeft, let rR = ringRight else { return resetGain() }
        let gain = Float(sum / Double(gains.count))
        let invDenom = 1 / Float(held + 1)
        for played in 0..<held {
            let at = Self.wrap(ringAt + played, held)
            let left = rL[at].isFinite ? rL[at] : 0
            let right = rR[at].isFinite ? rR[at] : 0
            // Capped at the frame's own want, as a peak caught mid-attack isn't covered by the average yet
            let peak = max(abs(left), abs(right))
            let scale = min(gain, peak > Self.ceiling ? Self.ceiling / peak : 1) * Float(held - played) * invDenom
            rL[at] = left * scale
            rR[at] = right * scale
        }
        resetGain()
    }

    private mutating func resetGain() {
        gains.update(repeating: 1)
        envelope = Envelope(sum: Double(gains.count), sincePeak: gains.count)
        lowCount = 0
    }

    /// Single-pass stereo check; IEEE compare catches peaks over the ceiling, ±Inf and NaNs together
    private static func belowCeiling(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, frames: Int) -> Bool {
        let limit = SIMD4<Float>(repeating: ceiling)
        let rawL = UnsafeRawPointer(l)
        let rawR = UnsafeRawPointer(r)
        var i = 0
        while i + 4 <= frames {
            var ok = SIMDMask<SIMD4<Int32>>(repeating: true)
            let chunkEnd = min(i + 64, frames & ~3)
            while i < chunkEnd {
                let vL = rawL.loadUnaligned(fromByteOffset: i &* 4, as: SIMD4<Float>.self)
                let vR = rawR.loadUnaligned(fromByteOffset: i &* 4, as: SIMD4<Float>.self)
                ok .&= (simd_abs(vL) .<= limit) .& (simd_abs(vR) .<= limit)
                i += 4
            }
            if !all(ok) { return false }
        }
        while i < frames {
            guard abs(l[i]) <= ceiling && abs(r[i]) <= ceiling else { return false }
            i += 1
        }
        return true
    }

    /// Splits big locked-screen buffers into 256-frame chunks so a lone peak stays local
    private static let subBlockSize = 256

    /// Left alone until `prepare` has sized it
    mutating func process(_ left: UnsafeMutableBufferPointer<Float>, _ right: UnsafeMutableBufferPointer<Float>) {
        let window = gains.count
        let frames = min(left.count, right.count)
        guard window > 0, frames > 0, let l = left.baseAddress, let r = right.baseAddress,
              let gainsPtr = gains.baseAddress, let lowsPtr = lows.baseAddress else { return }
        if lowCount == 0, Self.belowCeiling(l, r, frames: frames) {
            processQuiet(l, r, frames: frames, window: window, gainsPtr: gainsPtr)
            return
        }
        if frames <= Self.subBlockSize {
            processActive(l, r, frames: frames, window: window, gainsPtr: gainsPtr, lowsPtr: lowsPtr)
            return
        }
        var start = 0
        while start < frames {
            let count = min(Self.subBlockSize, frames - start)
            let subL = l + start
            let subR = r + start
            if lowCount == 0, Self.belowCeiling(subL, subR, frames: count) {
                processQuiet(subL, subR, frames: count, window: window, gainsPtr: gainsPtr)
            } else {
                processActive(subL, subR, frames: count, window: window, gainsPtr: gainsPtr, lowsPtr: lowsPtr)
            }
            start += count
        }
    }

    private mutating func processQuiet(
        _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>,
        frames: Int, window: Int, gainsPtr: UnsafeMutablePointer<Float>
    ) {
        // No peaks left in the delay, only the release can still be changing
        delay(l, r, frames: frames)
        guard envelope.sincePeak < window else { return }
        let inverse = 1.0 / Double(window)
        let coef = self.coef
        var envelope = self.envelope
        for index in 0..<frames {
            let gain = envelope.next(1, coef: coef, history: gainsPtr, window: window, inverse: inverse)
            if envelope.sincePeak >= window { break }
            l[index] *= gain
            r[index] *= gain
        }
        self.envelope = envelope
    }

    private mutating func processActive(
        _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>,
        frames: Int, window: Int, gainsPtr: UnsafeMutablePointer<Float>, lowsPtr: UnsafeMutablePointer<Low>
    ) {
        let inverse = 1.0 / Double(window)
        let windowU32 = UInt32(window)
        let coef = self.coef
        let held = self.held
        let lo = SIMD2<Float>(repeating: -1)
        let hi = SIMD2<Float>(repeating: 1)
        var envelope = self.envelope
        // Keep these in locals so the compiler holds them in registers across pointer writes
        var lowHead = self.lowHead
        var lowCount = self.lowCount
        var ringAt = self.ringAt
        var frame = self.frame

        @inline(__always)
        func step(_ index: Int) -> (input: SIMD2<Float>, gain: Float) {
            var input = SIMD2<Float>(l[index], r[index])
            input.replace(with: 0, where: .!(simd_abs(input) .< .infinity))
            if lowCount > 0, (frame &- lowsPtr[lowHead].frame) >= windowU32 {
                lowHead = Self.wrap(lowHead + 1, window)
                lowCount -= 1
            }
            // Full gain can't lower the window's minimum, most samples never need a slot
            let absIn = simd_abs(input)
            let peak = max(absIn.x, absIn.y)
            if peak > Self.ceiling {
                let want = Self.ceiling / peak
                // A newer, lower want makes any higher one before it irrelevant
                while lowCount > 0, lowsPtr[Self.wrap(lowHead + lowCount - 1, window)].want >= want {
                    lowCount -= 1
                }
                lowsPtr[Self.wrap(lowHead + lowCount, window)] = Low(frame: frame, want: want)
                lowCount += 1
            }
            frame &+= 1
            let lowest = lowCount == 0 ? 1 : lowsPtr[lowHead].want
            return (input, envelope.next(lowest, coef: coef, history: gainsPtr, window: window, inverse: inverse))
        }

        if held > 0, let rL = ringLeft, let rR = ringRight {
            for index in 0..<frames {
                let (input, gain) = step(index)
                let out = SIMD2<Float>(rL[ringAt], rR[ringAt])
                rL[ringAt] = input.x
                rR[ringAt] = input.y
                ringAt = Self.wrap(ringAt + 1, held)
                // Clamped too, should rounding leave a hair over full scale
                let clamped = pointwiseMin(pointwiseMax(out * gain, lo), hi)
                l[index] = clamped.x
                r[index] = clamped.y
            }
        } else {
            for index in 0..<frames {
                let (input, gain) = step(index)
                let clamped = pointwiseMin(pointwiseMax(input * gain, lo), hi)
                l[index] = clamped.x
                r[index] = clamped.y
            }
        }
        (self.lowHead, self.lowCount, self.ringAt) = (lowHead, lowCount, ringAt)
        (self.frame, self.envelope) = (frame, envelope)
    }

    /// Back into `0..<count` from under `2 * count`, without the division % costs every frame
    @inline(__always) private static func wrap(_ index: Int, _ count: Int) -> Int {
        index >= count ? index - count : index
    }

    /// Shifts each channel by `held` frames, in one linear move when the buffer is wider than the delay
    private mutating func delay(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, frames: Int) {
        guard held > 0, var rL = ringLeft, var rR = ringRight, var tmp = scratch else { return }
        if frames >= held {
            let held = self.held
            let head = ringAt
            let shift = frames - held
            let bytes = shift * MemoryLayout<Float>.stride
            let tail = held - head
            @inline(__always)
            func shiftChannel(_ channel: UnsafeMutablePointer<Float>, ring: inout UnsafeMutablePointer<Float>) {
                tmp.update(from: channel + shift, count: held)
                if shift > 0 { memmove(channel + held, channel, bytes) }
                channel.update(from: ring + head, count: tail)
                if head > 0 { (channel + tail).update(from: ring, count: head) }
                swap(&ring, &tmp)
            }
            shiftChannel(left, ring: &rL)
            shiftChannel(right, ring: &rR)
            (ringLeft, ringRight, scratch, ringAt) = (rL, rR, tmp, 0)
            return
        }
        var done = 0
        while done < frames {
            let run = min(frames - done, held - ringAt)
            vDSP_vswap(left + done, 1, rL + ringAt, 1, vDSP_Length(run))
            vDSP_vswap(right + done, 1, rR + ringAt, 1, vDSP_Length(run))
            ringAt = Self.wrap(ringAt + run, held)
            done += run
        }
    }
}
