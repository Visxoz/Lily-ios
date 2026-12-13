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
        (0..<count).first { !isSilent(channels, at: $0) } ?? count
    }

    /// The frame after the last that is not silent, or 0
    static func soundEnd(_ channels: Channels, count: Int) -> Int {
        ((0..<count).last { !isSilent(channels, at: $0) }).map { $0 + 1 } ?? 0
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
        var step = gain.step
        // Each call moves `start` on, so it is set afresh for the second channel
        var start = gain.at(offset)
        vDSP_vrampmul(channels.left, 1, &start, &step, out[0] + offset, 1, vDSP_Length(count))
        start = gain.at(offset)
        vDSP_vrampmul(channels.right, 1, &start, &step, out[1] + offset, 1, vDSP_Length(count))
    }

    /// Fades `tail` out under `out` with equal power over `length` frames, `out` starting `offset` frames in; past
    /// the tail's `frames` it's silence
    static func fadeUnder(
        _ tail: Channels, frames: Int, into out: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, over length: Int, at offset: Int
    ) {
        for frame in 0..<count {
            let at = offset + frame
            let (rise, fall) = Automix.equalPower(Float(at) / Float(length))
            out[0][frame] *= rise
            out[1][frame] *= rise
            guard at < frames else { continue }
            out[0][frame] += tail.left[at] * fall
            out[1][frame] += tail.right[at] * fall
        }
    }

    /// The sound after a start, seek or stall would otherwise step in and click
    static func fadeIn(_ out: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, over length: Int) {
        let frames = min(count, length)
        for frame in 0..<frames {
            let gain = Float(frame + 1) / Float(length)
            out[0][frame] *= gain
            out[1][frame] *= gain
        }
    }
}
