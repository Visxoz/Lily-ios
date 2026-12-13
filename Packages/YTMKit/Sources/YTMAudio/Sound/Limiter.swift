import Accelerate
import Foundation

/// Lookahead peak limiter, last in the sound unit: it sees a peak 2 ms early, so it eases the gain down rather than
/// stepping it, and plays everything a constant `delay(rate:)` frames late.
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
    /// Each channel's last `delay` frames, the left's then the right's, played out next.
    private var ring = UnsafeMutableBufferPointer<Float>(start: nil, count: 0)
    /// Each window frame's gain after release, averaged for a smooth attack.
    private var gains = UnsafeMutableBufferPointer<Float>(start: nil, count: 0)
    /// Rising (frame, wanted gain) pairs: the front is the window's lowest.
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

    /// Sized for the output's rate while it isn't rendering, so the render thread never allocates, and cleared.
    mutating func prepare(rate: Double) {
        if rate != self.rate {
            deallocate()
            let window = Self.delay(rate: rate) + 1
            self.rate = rate
            ring = .allocate(capacity: 2 * (window - 1))
            gains = .allocate(capacity: window)
            lows = .allocate(capacity: window)
            coef = 1 - exp(-1 / Float(Self.releaseSeconds * max(rate, 1)))
        }
        ring.update(repeating: 0)
        (ringAt, gainAt, lowHead) = (0, 0, 0)
        resetGain()
    }

    func deallocate() {
        ring.deallocate()
        gains.deallocate()
        lows.deallocate()
    }

    /// For a seek or load: what's held back fades out over the delay rather than stopping dead, at the gain it had,
    /// and what follows starts from no limiting.
    mutating func cut() {
        let held = ring.count / 2
        guard held > 0 else { return resetGain() }
        let gain = Float(sum / Double(gains.count))
        for played in 0..<held {
            let at = (ringAt + played) % held
            // Capped at the frame's own want, as a peak caught mid-attack isn't covered by the average yet
            let peak = max(abs(ring[at]), abs(ring[held + at]))
            let scale = min(gain, peak > Self.ceiling ? Self.ceiling / peak : 1) * Float(held - played) / Float(held + 1)
            ring[at] *= scale
            ring[held + at] *= scale
        }
        resetGain()
    }

    private mutating func resetGain() {
        gains.update(repeating: 1)
        sum = Double(gains.count)
        (lowCount, release, sincePeak) = (0, 1, gains.count)
    }

    /// Left alone until `prepare` has sized it.
    mutating func process(_ left: UnsafeMutableBufferPointer<Float>, _ right: UnsafeMutableBufferPointer<Float>) {
        let window = gains.count
        guard window > 0 else { return }
        let frames = min(left.count, right.count)
        let held = window - 1
        if sincePeak >= window, vDSP.maximumMagnitude(left) <= Self.ceiling, vDSP.maximumMagnitude(right) <= Self.ceiling {
            // Nothing to turn down: only the delay runs.
            lowCount = 0
            delay(left, right, frames: frames)
            return
        }
        for index in 0..<frames {
            let peak = max(abs(left[index]), abs(right[index]))
            let want = peak > Self.ceiling ? Self.ceiling / peak : 1
            // Fallen out of the window, making room for this frame's.
            if lowCount > 0, Int(frame &- lows[lowHead].frame) >= window {
                lowHead = Self.wrap(lowHead + 1, window)
                lowCount -= 1
            }
            // A newer, lower want makes any higher one before it irrelevant.
            while lowCount > 0, lows[Self.wrap(lowHead + lowCount - 1, window)].want >= want {
                lowCount -= 1
            }
            lows[Self.wrap(lowHead + lowCount, window)] = Low(frame: frame, want: want)
            lowCount += 1
            frame &+= 1
            // Down at once to the window's lowest, back up over `releaseSeconds`.
            release = min(min(release + (Self.releaseTarget - release) * coef, 1), lows[lowHead].want)
            sincePeak = release < 1 ? 0 : sincePeak + 1
            // Averaged over the window, every gain it holds is at most the want of the frame now leaving the delay,
            // so it reaches it in time.
            sum += Double(release) - Double(gains[gainAt])
            gains[gainAt] = release
            gainAt = Self.wrap(gainAt + 1, window)
            let gain: Float
            if sincePeak >= window {
                // Snapped back, so rounding leaves nothing below 1 once idle.
                sum = Double(window)
                gain = 1
            } else {
                gain = Float(sum / Double(window))
            }
            if held > 0 {
                (left[index], ring[ringAt]) = (ring[ringAt], left[index])
                (right[index], ring[held + ringAt]) = (ring[held + ringAt], right[index])
                ringAt = Self.wrap(ringAt + 1, held)
            }
            // Clamped too, should rounding leave a hair over full scale.
            left[index] = min(max(left[index] * gain, -1), 1)
            right[index] = min(max(right[index] * gain, -1), 1)
        }
    }

    /// Back into `0..<count` from under `2 * count`, without the division % costs every frame.
    @inline(__always) private static func wrap(_ index: Int, _ count: Int) -> Int {
        index >= count ? index - count : index
    }

    /// Swaps each frame for the one `delay` frames before it, a run at a time.
    private mutating func delay(_ left: UnsafeMutableBufferPointer<Float>, _ right: UnsafeMutableBufferPointer<Float>, frames: Int) {
        let held = ring.count / 2
        guard held > 0, let stored = ring.baseAddress, let l = left.baseAddress, let r = right.baseAddress else { return }
        var done = 0
        while done < frames {
            let run = min(frames - done, held - ringAt)
            vDSP_vswap(l + done, 1, stored + ringAt, 1, vDSP_Length(run))
            vDSP_vswap(r + done, 1, stored + held + ringAt, 1, vDSP_Length(run))
            ringAt = (ringAt + run) % held
            done += run
        }
    }
}
