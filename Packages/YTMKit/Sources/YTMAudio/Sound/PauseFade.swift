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
            // Steady, full passes untouched, silence clears straight without reading input
            applySteady(l, r, frames: frames)
            return
        }
        let step = Float(1 / (Self.seconds * max(rate, 1)))
        var frame = 0
        if value < target {
            while frame < frames, value < target {
                value = min(value + step, target)
                let gain = value * value
                l[frame] *= gain
                r[frame] *= gain
                frame += 1
            }
        } else {
            while frame < frames, value > target {
                value = max(value - step, target)
                let gain = value * value
                l[frame] *= gain
                r[frame] *= gain
                frame += 1
            }
        }
        if frame < frames {
            applySteady(l + frame, r + frame, frames: frames - frame)
        }
    }

    private func applySteady(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, frames: Int) {
        guard value != 1 else { return }
        if value == 0 {
            vDSP_vclr(l, 1, vDSP_Length(frames))
            vDSP_vclr(r, 1, vDSP_Length(frames))
            return
        }
        var gain = value * value
        vDSP_vsmul(l, 1, &gain, l, 1, vDSP_Length(frames))
        vDSP_vsmul(r, 1, &gain, r, 1, vDSP_Length(frames))
    }
}
