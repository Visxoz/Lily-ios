import Accelerate
import Foundation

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
    private(set) var sum = 0.0
    private var lowHead = 0
    private var lowCount = 0
    private var ringAt = 0
    private var gainAt = 0
    private var frame: UInt32 = 0
    /// The gain after release, before the average.
    private var release: Float = 1
    /// Frames since one wanted less than full gain.
    private(set) var sincePeak = 0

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
        (ringAt, gainAt, lowHead) = (0, 0, 0)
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
            // Capped at the frame's own want, as a peak caught mid-attack isn't covered by the average yet
            let peak = max(abs(rL[at]), abs(rR[at]))
            let scale = min(gain, peak > Self.ceiling ? Self.ceiling / peak : 1) * Float(held - played) * invDenom
            rL[at] *= scale
            rR[at] *= scale
        }
        resetGain()
    }

    private mutating func resetGain() {
        gains.update(repeating: 1)
        sum = Double(gains.count)
        (lowCount, release, sincePeak) = (0, 1, gains.count)
    }

    /// Left alone until `prepare` has sized it
    mutating func process(_ left: UnsafeMutableBufferPointer<Float>, _ right: UnsafeMutableBufferPointer<Float>) {
        let window = gains.count
        let frames = min(left.count, right.count)
        guard window > 0, frames > 0, let l = left.baseAddress, let r = right.baseAddress,
              let gainsPtr = gains.baseAddress, let lowsPtr = lows.baseAddress else { return }
        if sincePeak >= window {
            var peakL: Float = 0
            vDSP_maxmgv(l, 1, &peakL, vDSP_Length(frames))
            if peakL <= Self.ceiling {
                var peakR: Float = 0
                vDSP_maxmgv(r, 1, &peakR, vDSP_Length(frames))
                if peakR <= Self.ceiling {
                    // Nothing to turn down, only the delay runs
                    lowCount = 0
                    delay(l, r, frames: frames)
                    return
                }
            }
        }
        let invWindow = 1.0 / Double(window)
        let windowDouble = Double(window)
        let coef = self.coef
        let held = self.held
        // Hoist scalar fields into locals so LLVM keeps them in registers across raw-pointer writes
        var lowHead = self.lowHead
        var lowCount = self.lowCount
        var ringAt = self.ringAt
        var gainAt = self.gainAt
        var frame = self.frame
        var release = self.release
        var sincePeak = self.sincePeak
        var sum = self.sum
        if let rL = ringLeft, let rR = ringRight {
            for index in 0..<frames {
                let inL = l[index]
                let inR = r[index]
                let peak = max(abs(inL), abs(inR))
                let want = peak > Self.ceiling ? Self.ceiling / peak : 1
                // Fallen out of the window, making room for this frame's
                if lowCount > 0, Int(frame &- lowsPtr[lowHead].frame) >= window {
                    lowHead = Self.wrap(lowHead + 1, window)
                    lowCount -= 1
                }
                // A newer, lower want makes any higher one before it irrelevant
                while lowCount > 0, lowsPtr[Self.wrap(lowHead + lowCount - 1, window)].want >= want {
                    lowCount -= 1
                }
                lowsPtr[Self.wrap(lowHead + lowCount, window)] = Low(frame: frame, want: want)
                lowCount += 1
                frame &+= 1
                // Down at once to the window's lowest, back up over `releaseSeconds`
                release = min(min(release + (Self.releaseTarget - release) * coef, 1), lowsPtr[lowHead].want)
                sincePeak = release < 1 ? 0 : sincePeak + 1
                // Averaged over the window, every gain it holds is at most the want of the frame now leaving the delay,
                // so it reaches it in time
                sum += Double(release) - Double(gainsPtr[gainAt])
                gainsPtr[gainAt] = release
                gainAt = Self.wrap(gainAt + 1, window)
                let gain: Float
                if sincePeak >= window {
                    // Snapped back, so rounding leaves nothing below 1 once idle
                    sum = windowDouble
                    gain = 1
                } else {
                    gain = Float(sum * invWindow)
                }
                let outL = rL[ringAt]
                rL[ringAt] = inL
                let outR = rR[ringAt]
                rR[ringAt] = inR
                ringAt = Self.wrap(ringAt + 1, held)
                // Clamped too, should rounding leave a hair over full scale
                l[index] = min(max(outL * gain, -1), 1)
                r[index] = min(max(outR * gain, -1), 1)
            }
        } else {
            for index in 0..<frames {
                let inL = l[index]
                let inR = r[index]
                let peak = max(abs(inL), abs(inR))
                let want = peak > Self.ceiling ? Self.ceiling / peak : 1
                if lowCount > 0, Int(frame &- lowsPtr[lowHead].frame) >= window {
                    lowHead = Self.wrap(lowHead + 1, window)
                    lowCount -= 1
                }
                while lowCount > 0, lowsPtr[Self.wrap(lowHead + lowCount - 1, window)].want >= want {
                    lowCount -= 1
                }
                lowsPtr[Self.wrap(lowHead + lowCount, window)] = Low(frame: frame, want: want)
                lowCount += 1
                frame &+= 1
                release = min(min(release + (Self.releaseTarget - release) * coef, 1), lowsPtr[lowHead].want)
                sincePeak = release < 1 ? 0 : sincePeak + 1
                sum += Double(release) - Double(gainsPtr[gainAt])
                gainsPtr[gainAt] = release
                gainAt = Self.wrap(gainAt + 1, window)
                let gain: Float
                if sincePeak >= window {
                    sum = windowDouble
                    gain = 1
                } else {
                    gain = Float(sum * invWindow)
                }
                l[index] = min(max(inL * gain, -1), 1)
                r[index] = min(max(inR * gain, -1), 1)
            }
        }
        (self.lowHead, self.lowCount, self.ringAt, self.gainAt) = (lowHead, lowCount, ringAt, gainAt)
        (self.frame, self.release, self.sincePeak, self.sum) = (frame, release, sincePeak, sum)
    }

    /// Back into `0..<count` from under `2 * count`, without the division % costs every frame
    @inline(__always) private static func wrap(_ index: Int, _ count: Int) -> Int {
        index >= count ? index - count : index
    }

    /// Shifts each channel by `held` frames, in one linear move when the buffer is wider than the delay
    private mutating func delay(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, frames: Int) {
        guard held > 0, var rL = ringLeft, var rR = ringRight, var tmp = scratch else { return }
        if frames >= held {
            let shift = frames - held
            let bytes = shift * MemoryLayout<Float>.stride
            let tail = held - ringAt
            tmp.update(from: left + shift, count: held)
            if shift > 0 { memmove(left + held, left, bytes) }
            left.update(from: rL + ringAt, count: tail)
            if ringAt > 0 { (left + tail).update(from: rL, count: ringAt) }
            swap(&rL, &tmp)
            tmp.update(from: right + shift, count: held)
            if shift > 0 { memmove(right + held, right, bytes) }
            right.update(from: rR + ringAt, count: tail)
            if ringAt > 0 { (right + tail).update(from: rR, count: ringAt) }
            swap(&rR, &tmp)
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
