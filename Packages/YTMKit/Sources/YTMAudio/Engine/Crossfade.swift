import Accelerate
import Foundation

/// Worked out once both items' silences are known
struct FadePlan {
    let from: Track
    /// The outgoing item's frame where the fade starts
    let start: Int64
    /// Output frames of the blend
    let length: Int64
    let mixer: Automix.Mixer
    /// Both decks, nil plays both as they are
    let decks: Automix.Decks?
    /// Automix's style, whether it runs on one beat clock, each window's beat source and the song seconds left as it
    /// was planned, for the log
    typealias Made = (style: Automix.Style, synced: Bool, tail: Automix.Beats.Source?, intro: Automix.Beats.Source?, left: Double)
    let made: Made?
}

struct Fade {
    let from: Track
    let length: Int64
    let mixer: Automix.Mixer
    var mixed: Int64 = 0

    var remaining: Int64 { length - mixed }
}

enum Crossfade {
    /// About -60 dBFS, quieter than this a frame counts as silence
    static let silence: Float = 0.001

    /// A stereo run of samples, a mono source gives the same channel twice
    typealias Channels = (left: UnsafePointer<Float>, right: UnsafePointer<Float>)

    static func mono(_ channels: Channels, count: Int, into mono: UnsafeMutablePointer<Float>) {
        var half: Float = 0.5
        vDSP_vasm(channels.left, 1, channels.right, 1, &half, mono, 1, vDSP_Length(count))
    }

    static func isSilent(_ channels: Channels, at frame: Int) -> Bool {
        abs(channels.left[frame]) < silence && abs(channels.right[frame]) < silence
    }

    static func leadingSilence(_ channels: Channels, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let chunk = 512
        var offset = 0
        while offset < count {
            let run = min(chunk, count - offset)
            var peakL: Float = 0
            vDSP_maxmgv(channels.left + offset, 1, &peakL, vDSP_Length(run))
            if peakL < silence {
                var peakR: Float = 0
                vDSP_maxmgv(channels.right + offset, 1, &peakR, vDSP_Length(run))
                if peakR < silence {
                    offset += run
                    continue
                }
            }
            for frame in offset..<(offset + run) where !isSilent(channels, at: frame) {
                return frame
            }
            offset += run
        }
        return count
    }

    /// The frame after the last that is not silent, or 0
    static func soundEnd(_ channels: Channels, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let chunk = 512
        var end = count
        while end > 0 {
            let start = max(end - chunk, 0)
            let run = end - start
            var peakL: Float = 0
            vDSP_maxmgv(channels.left + start, 1, &peakL, vDSP_Length(run))
            if peakL < silence {
                var peakR: Float = 0
                vDSP_maxmgv(channels.right + start, 1, &peakR, vDSP_Length(run))
                if peakR < silence {
                    end = start
                    continue
                }
            }
            for frame in stride(from: end - 1, through: start, by: -1) where !isSilent(channels, at: frame) {
                return frame + 1
            }
            end = start
        }
        return 0
    }

    /// Across a buffer, so a change of normalisation is heard as a glide, never a click
    struct Ramp {
        let from: Float
        let length: Int
        /// Stored, as the mixer reads the ramp every frame
        let step: Float

        init(from: Float, to: Float, length: Int) {
            (self.from, self.length) = (from, length)
            step = (to - from) / Float(max(length, 1))
        }

        func at(_ frame: Int) -> Float {
            from + step * Float(min(frame, length))
        }
    }

    /// `offset` is both the frame of `out` and the frame of the ramp
    static func copy(_ channels: Channels, gain: Ramp, count: Int, into out: UnsafePointer<UnsafeMutablePointer<Float>>, at offset: Int) {
        guard count > 0 else { return }
        let dstL = out[0] + offset
        let dstR = out[1] + offset
        if gain.step == 0 {
            if gain.from == 1 {
                dstL.update(from: channels.left, count: count)
                dstR.update(from: channels.right, count: count)
            } else {
                var factor = gain.from
                vDSP_vsmul(channels.left, 1, &factor, dstL, 1, vDSP_Length(count))
                vDSP_vsmul(channels.right, 1, &factor, dstR, 1, vDSP_Length(count))
            }
            return
        }
        let rampEnd = max(min(gain.length - offset, count), 0)
        if rampEnd > 0 {
            var step = gain.step
            // Each call moves `start` on, so it is set afresh for the second channel
            var start = gain.at(offset)
            vDSP_vrampmul(channels.left, 1, &start, &step, dstL, 1, vDSP_Length(rampEnd))
            start = gain.at(offset)
            vDSP_vrampmul(channels.right, 1, &start, &step, dstR, 1, vDSP_Length(rampEnd))
        }
        let tail = count - rampEnd
        if tail > 0 {
            let endGain = gain.at(gain.length)
            if endGain == 1 {
                (dstL + rampEnd).update(from: channels.left + rampEnd, count: tail)
                (dstR + rampEnd).update(from: channels.right + rampEnd, count: tail)
            } else {
                var factor = endGain
                vDSP_vsmul(channels.left + rampEnd, 1, &factor, dstL + rampEnd, 1, vDSP_Length(tail))
                vDSP_vsmul(channels.right + rampEnd, 1, &factor, dstR + rampEnd, 1, vDSP_Length(tail))
            }
        }
    }

    /// Fades `tail` out under `out` with equal power over `length` frames, `out` starting `offset` frames in, past
    /// the tail's `frames` it's silence
    static func fadeUnder(
        _ tail: Channels, frames: Int, into out: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, over length: Int, at offset: Int
    ) {
        guard count > 0, length > 0 else { return }
        let invLength = 1 / Float(length)
        let outL = out[0]
        let outR = out[1]
        for frame in 0..<count {
            let at = offset + frame
            let (rise, fall) = Automix.equalPower(Float(at) * invLength)
            outL[frame] *= rise
            outR[frame] *= rise
            guard at < frames else { continue }
            outL[frame] += tail.left[at] * fall
            outR[frame] += tail.right[at] * fall
        }
    }

    /// The sound after a start, seek or stall would otherwise step in and click
    static func fadeIn(_ out: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, over length: Int) {
        let frames = min(count, length)
        guard frames > 0, length > 0 else { return }
        var step = 1 / Float(length)
        var start = step
        vDSP_vrampmul(out[0], 1, &start, &step, out[0], 1, vDSP_Length(frames))
        start = step
        vDSP_vrampmul(out[1], 1, &start, &step, out[1], 1, vDSP_Length(frames))
    }
}
