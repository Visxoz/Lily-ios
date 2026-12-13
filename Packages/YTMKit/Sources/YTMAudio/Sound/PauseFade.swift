import Accelerate

/// Eases a pause out and a resume, mute or sleep timer step in over `seconds`, squared as volume is so it sounds even.
struct PauseFade {
    static let seconds = 0.2

    /// 0 while paused, otherwise the level's root, so it settles on the level itself.
    var target: Float = 1
    /// Snapped to 0 by a seek or load while paused, so play fades back in from nothing.
    var value: Float = 1

    mutating func process(_ left: UnsafeMutableBufferPointer<Float>, _ right: UnsafeMutableBufferPointer<Float>, rate: Double) {
        let frames = min(left.count, right.count)
        guard frames > 0, let l = left.baseAddress, let r = right.baseAddress else { return }
        guard value != target else {
            // Steady: full passes untouched, anything else is one multiply.
            guard value != 1 else { return }
            var gain = value * value
            vDSP_vsmul(l, 1, &gain, l, 1, vDSP_Length(frames))
            vDSP_vsmul(r, 1, &gain, r, 1, vDSP_Length(frames))
            return
        }
        let step = Float(1 / (Self.seconds * max(rate, 1)))
        for frame in 0..<frames {
            value = value < target ? min(value + step, target) : max(value - step, target)
            let gain = value * value
            l[frame] *= gain
            r[frame] *= gain
        }
    }
}
