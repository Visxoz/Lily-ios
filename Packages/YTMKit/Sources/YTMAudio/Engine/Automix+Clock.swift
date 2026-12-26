extension Automix {
    /// Beats through a synced blend by output frame, at the outgoing tempo, then ramping linearly in time to the
    /// incoming's, then held, beat 0 the incoming's first landing beat
    struct TempoClock: Sendable {
        /// Beats at output frame 0, minus the incoming's pickup within half a frame
        let first: Double
        /// Output frames a beat lasts before the ramp and after it, the incoming's folded
        let outPeriod: Double
        let inPeriod: Double
        /// Beats where the ramp starts and ends and the blend ends, whole bars from beat 0
        let rampFrom: Double
        let rampTo: Double
        let end: Double

        /// Output frame where the ramp starts
        var rampStart: Double { (rampFrom - first) * outPeriod }
        /// Output frame where the ramp ends, its beats at the mean of the two tempi
        var rampEnd: Double { rampStart + 2 * (rampTo - rampFrom) / (1 / outPeriod + 1 / inPeriod) }
        /// The blend's length in output frames, not rounded
        var frames: Double { rampEnd + (end - rampTo) * inPeriod }

        /// The output frame where the clock reaches `beats`
        func frame(at beats: Double) -> Double {
            if beats <= rampFrom { return (beats - first) * outPeriod }
            if beats >= rampTo { return rampEnd + (beats - rampTo) * inPeriod }
            let (t1, ko, u) = (rampStart, 1 / outPeriod, beats - rampFrom)
            // The ramp's quadratic solved in the form that stays exact for equal tempi
            return t1 + 2 * u / (ko + (ko * ko + 2 * (1 / inPeriod - ko) * u / (rampEnd - t1)).squareRoot())
        }

        /// Output frames a beat lasts at `frame`
        func period(at frame: Double) -> Double {
            let (t1, t2) = (rampStart, rampEnd)
            if frame <= t1 { return outPeriod }
            if frame >= t2 { return inPeriod }
            let ko = 1 / outPeriod
            return 1 / (ko + (1 / inPeriod - ko) * (frame - t1) / (t2 - t1))
        }

        /// The outgoing as it is to the ramp, the incoming as it is after it, nil should the stretch refuse a speed
        var decks: Decks? {
            let (out, into) = (outPeriod / inPeriod, inPeriod / outPeriod)
            let (t1, t2) = (rampStart, rampEnd)
            guard t2 > max(t1, 0) else { return nil }
            // Zero-lead blends with no pickup start ramping at frame 0, skipping a zero-width lead segment
            let outPoints: [Stretch.Point] = t1 > 1e-6 ? [(0, 1), (t1, 1), (t2, out)] : [(0, 1), (t2, out)]
            let inPoints: [Stretch.Point] = t1 > 1e-6 ? [(0, into), (t1, into), (t2, 1)] : [(0, into), (t2, 1)]
            guard let outgoing = Stretch(outPoints), let incoming = Stretch(inPoints) else { return nil }
            return Decks(outgoing: outgoing, incoming: incoming)
        }
    }

    /// A stretched blend's two decks from its first output frame, on one clock
    struct Decks: Equatable, Sendable {
        let outgoing: Stretch
        let incoming: Stretch
    }
}
