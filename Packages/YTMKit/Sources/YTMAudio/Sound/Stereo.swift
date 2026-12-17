import Accelerate
import Foundation

/// Crossfeed, widening, mono and balance, in the sound unit after the equaliser, so a change is heard at
/// once. Each change ramps in, and while all are out the samples pass untouched
struct Stereo {
    /// As bs2b, the other side's sound under about 700 Hz is fed across
    static let cutHz: Float = 700
    /// The share of the highs' difference pushed onto each side, raising their side signal by half, 3.5 dB
    static let widen: Float = 0.25
    /// How long a change takes, so turning one on or off never clicks
    static let rampSeconds: Float = 0.05
    /// Chunks between low-pass denormal flushes, keeping 4,096-frame locked-screen buffers out of subnormals
    private static let flushChunk = 256

    /// G, the feed's share of a side's lows, with G / (1 - G) its level under the direct side's, 0 is off
    var crossfeed: Float = 0
    var widen = false
    var mono = false
    /// -1 is the left side alone, 1 the right
    var balance: Float = 0
    /// The feed, widening, mono and balance heard, moving towards the settings a step a frame, all 0 is idle
    private var now: (feed: Float, widen: Float, mono: Float, balance: Float) = (0, 0, 0, 0)
    /// Each side's gain for `now.balance`, kept so a settled balance does no trig
    private var gains: (left: Float, right: Float) = (1, 1)
    /// Each side low-passed, for crossfeed and widening
    private var lows = SIMD2<Float>.zero
    /// The low-pass's coefficient, for `rate`
    private var pole: Float = 0
    private var rate = 0.0

    private var target: (feed: Float, widen: Float, mono: Float, balance: Float) {
        (crossfeed, widen ? 1 : 0, mono ? 1 : 0, balance)
    }

    var settledOnSilence: Bool { now == target && lows == .zero }

    mutating func reset() {
        lows = .zero
    }

    mutating func process(_ left: UnsafeMutableBufferPointer<Float>, _ right: UnsafeMutableBufferPointer<Float>, rate: Double) {
        let frames = min(left.count, right.count)
        guard frames > 0 else { return }
        let target = self.target
        let ramping = now != target
        if rate == 0 || (!ramping && target == (0, 0, 0, 0)) {
            lows = .zero
            return
        }
        guard let l = left.baseAddress, let r = right.baseAddress else { return }
        if !ramping {
            processSettled(l, r, frames: frames, rate: rate)
            return
        }
        if rate != self.rate {
            pole = 1 - exp(-2 * .pi * Self.cutHz / Float(rate))
            self.rate = rate
        }
        let pole = self.pole
        let step = 1 / (Self.rampSeconds * Float(rate))
        // Hoist state into locals so raw-pointer writes never spill fields, then exit early to the settled path
        var now = self.now
        var gains = self.gains
        var lows = self.lows
        var frame = 0
        while frame < frames, now != target {
            let end = min(frame + Self.flushChunk, frames)
            while frame < end, now != target {
                let prevBalance = now.balance
                now = (
                    Self.toward(now.feed, target.feed, by: step), Self.toward(now.widen, target.widen, by: step),
                    Self.toward(now.mono, target.mono, by: step), Self.toward(now.balance, target.balance, by: step)
                )
                if now.balance != prevBalance { gains = Self.sides(now.balance) }
                let sL = l[frame]
                let sR = r[frame]
                lows += pole * (SIMD2(sL, sR) - lows)
                var shift = now.feed * (lows.y - lows.x)
                shift += now.widen * Self.widen * ((sL - lows.x) - (sR - lows.y))
                let (fedL, fedR) = (sL + shift, sR - shift)
                shift = now.mono * 0.5 * (fedR - fedL)
                l[frame] = (fedL + shift) * gains.left
                r[frame] = (fedR - shift) * gains.right
                frame += 1
            }
            lows = SIMD2(lows.x.flushed, lows.y.flushed)
        }
        (self.now, self.gains, self.lows) = (now, gains, lows)
        if frame < frames {
            processSettled(l + frame, r + frame, frames: frames - frame, rate: rate)
        }
    }

    private mutating func processSettled(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, frames: Int, rate: Double) {
        if now == (0, 0, 0, 0) {
            lows = .zero
            return
        }
        if (now.feed == 0 && now.widen == 0) || now.mono == 1 {
            lows = .zero
            if now.mono == 0 {
                Self.scale(l, by: gains.left, frames: frames)
                Self.scale(r, by: gains.right, frames: frames)
            } else {
                // Crossfeed and widening cancel in mono since (sL + shift) + (sR - shift) == sL + sR
                var half: Float = 0.5
                vDSP_vasm(l, 1, r, 1, &half, l, 1, vDSP_Length(frames))
                if gains.left == gains.right {
                    Self.scale(l, by: gains.left, frames: frames)
                    r.update(from: l, count: frames)
                } else {
                    Self.scale(l, into: r, by: gains.right, frames: frames)
                    Self.scale(l, by: gains.left, frames: frames)
                }
            }
            return
        }
        if rate != self.rate {
            pole = 1 - exp(-2 * .pi * Self.cutHz / Float(rate))
            self.rate = rate
        }
        let pole = self.pole
        let feed = now.feed
        let widenGain = now.widen * Self.widen
        let hasBalance = now.balance != 0
        let (gL, gR) = gains
        var lows = self.lows
        var start = 0
        while start < frames {
            let end = min(start + Self.flushChunk, frames)
            for frame in start..<end {
                let sL = l[frame]
                let sR = r[frame]
                lows += pole * (SIMD2(sL, sR) - lows)
                // Both sides move by the same amount, so a centred sound is kept, lows across and highs apart
                var shift = feed * (lows.y - lows.x)
                if widenGain != 0 { shift += widenGain * ((sL - lows.x) - (sR - lows.y)) }
                let outL = sL + shift
                let outR = sR - shift
                l[frame] = hasBalance ? outL * gL : outL
                r[frame] = hasBalance ? outR * gR : outR
            }
            lows = SIMD2(lows.x.flushed, lows.y.flushed)
            start = end
        }
        self.lows = lows
    }

    /// Each side's gain, keeping their power, both exactly 1 centred, the limiter catches a hard pan's extra 3 dB
    static func sides(_ balance: Float) -> (left: Float, right: Float) {
        guard balance != 0 else { return (1, 1) }
        // Both sines, as sin(0) is exactly 0 but cos(.pi / 2) isn't, Swift's pi being rounded down
        let root2 = Float(2).squareRoot()
        return (sin((1 - balance) * .pi / 4) * root2, sin((1 + balance) * .pi / 4) * root2)
    }

    private static func scale(_ buffer: UnsafeMutablePointer<Float>, by gain: Float, frames: Int) {
        guard gain != 1 else { return }
        if gain == 0 {
            vDSP_vclr(buffer, 1, vDSP_Length(frames))
            return
        }
        var g = gain
        vDSP_vsmul(buffer, 1, &g, buffer, 1, vDSP_Length(frames))
    }

    private static func scale(_ source: UnsafePointer<Float>, into dest: UnsafeMutablePointer<Float>, by gain: Float, frames: Int) {
        if gain == 0 {
            vDSP_vclr(dest, 1, vDSP_Length(frames))
        } else if gain == 1 {
            dest.update(from: source, count: frames)
        } else {
            var g = gain
            vDSP_vsmul(source, 1, &g, dest, 1, vDSP_Length(frames))
        }
    }

    private static func toward(_ now: Float, _ target: Float, by step: Float) -> Float {
        now < target ? min(now + step, target) : max(now - step, target)
    }
}
