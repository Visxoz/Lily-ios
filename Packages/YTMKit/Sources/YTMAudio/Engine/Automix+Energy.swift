import Foundation

extension Automix.Analysis {
    func relativeDB(at frame: Double) -> Double? {
        guard let energy else { return nil }
        return Self.relativeDB(in: energy.span, at: frame, interval: energyInterval)
    }

    /// Interpolate the half-dB samples relative to this window's loud level.
    static func relativeDB(in cells: Span<UInt8>, at frame: Double, interval: Double) -> Double? {
        guard !cells.isEmpty, interval > 0, frame.isFinite else { return nil }
        let position = min(max(frame / interval - 0.5, 0), Double(cells.count - 1))
        let cell = Int(position)
        let a = Double(cells[cell])
        let b = Double(cells[min(cell + 1, cells.count - 1)])
        return (a + (b - a) * (position - Double(cell))) * 0.5 - 100
    }

    /// Count only consecutive quiet cells so a dip before a final accent cannot hide it.
    func quietEdge(below db: Double, ending: Bool = true, protectSwells: Bool = false) -> Double {
        guard let energy else { return 0 }
        let threshold = (db + 100) * 2
        let cells = energy.span
        var peak = 0.0
        var peakOffset = 0
        for offset in 0..<cells.count {
            let index = ending ? cells.count - 1 - offset : offset
            let value = Double(cells[index])
            if value > threshold { return Double(offset) * energyInterval }
            if protectSwells {
                // Stop after a rise over 6 dB that emerges above the usual −25 dB trim floor.
                if peak > 150, value < peak - 12 { return Double(peakOffset) * energyInterval }
                if value > peak { (peak, peakOffset) = (value, offset) }
            }
        }
        return Double(frames)
    }

    /// What a blend with its middle at `frame` costs where the song has faded over 9 dB there, as then one song is heard
    /// arriving, not two mixed, every 4 dB further as much as a phrase marker
    func fadedCost(at frame: Double) -> Double {
        max(0, (-9 - (relativeDB(at: frame) ?? 0)) / 4)
    }

    func levelChange(into intro: Self, gainRatio: Float) -> Double? {
        guard let loudDB, let next = intro.loudDB, gainRatio > 0, gainRatio.isFinite else { return nil }
        return Double(next) - Double(loudDB) + 20 * log10(Double(gainRatio))
    }

    /// Compare a 300 ms vocal entrance at successively quieter points in an unsung decay.
    func pickupAdvance(into intro: Self, rate: Double, gainRatio: Float, quiet: Double, limit: Double) -> Double {
        guard let delta = levelChange(into: intro, gainRatio: gainRatio), let energy,
              let first = intro.relativeDB(at: rate / 4), let second = intro.relativeDB(at: 0.75 * rate) else { return quiet }
        let opening = first + delta
        let earliest = min(limit, quietEdge(below: min(-9, opening - 3), protectSwells: true))
        let interval = energyInterval
        guard earliest > quiet, earliest >= 2 * interval else { return quiet }

        func steps(_ advance: Double) -> (entry: Double, worst: Double)? {
            let start = Double(frames) - advance - 0.3 * rate
            let cells = energy.span
            guard let previous = Self.relativeDB(in: cells, at: start - 0.75 * rate, interval: interval),
                  let before = Self.relativeDB(in: cells, at: start - rate / 4, interval: interval),
                  let during = Self.relativeDB(in: cells, at: start + rate / 10, interval: interval) else { return nil }
            if advance > quiet, during > min(-3, opening + 6) { return nil }
            // Integrated equal-power gains in the first half second give 30% outgoing and 70% incoming power.
            let mixed = Automix.combinedDB(during - 5.23, opening - 1.55)
            let entry = abs(before - mixed)
            return (entry, max(abs(previous - before), entry, abs(mixed - (second + delta))))
        }
        guard let current = steps(quiet), current.entry > 3 else { return quiet }
        var best = quiet
        var cost = current.worst - 3
        var previous = Double.infinity
        for threshold in stride(from: -9.0, through: -21, by: -3) {
            let candidate = threshold == -9 ? earliest : min(earliest, quietEdge(below: threshold))
            if candidate <= quiet || candidate < 2 * interval { break }
            if candidate == previous { continue }
            previous = candidate
            if let change = steps(candidate), change.entry < current.entry - 3, change.worst < cost {
                best = candidate
                cost = change.worst
            }
        }
        return best
    }
}

extension Automix {
    // Equal-power gain in dB at sixteenths of the overlap, excluding the two unmixed endpoints.
    private static let gainDB = [-20.2, -14.2, -10.7, -8.3, -6.5, -5.1, -4.0, -3.0, -2.2, -1.6, -1.1, -0.7, -0.4, -0.2, -0.04]

    /// The quieter deck adds at most 3 dB, and little when the levels are 10 dB apart.
    fileprivate static func combinedDB(_ a: Double, _ b: Double) -> Double {
        max(a, b) + max(0, 3 - 0.3 * abs(a - b))
    }

    /// Estimate dips on the playback clock without rendering candidates or touching the audio buffers.
    static func energyCost(tail: Analysis, intro: Analysis, start: Int, frames: Int, decks: Decks?) -> Double {
        guard frames > 0, let tailEnergy = tail.energy, let introEnergy = intro.energy else { return 0 }
        let outgoingCells = tailEnergy.span
        let incomingCells = introEnergy.span
        let (outStep, inStep) = (tail.energyInterval, intro.energyInterval)
        let end = decks?.incoming.songFrames(Double(frames)) ?? Double(frames)
        guard let opening = Analysis.relativeDB(in: outgoingCells, at: Double(start), interval: outStep),
              let closing = Analysis.relativeDB(in: incomingCells, at: end, interval: inStep) else { return 0 }
        // Either deck plays alone at its endpoint. A late entry can leave an entire fade-out uncovered.
        var worst = -min(opening, closing)
        let step = Double(frames) < 24 * outStep ? 2 : 1
        for i in stride(from: step - 1, to: gainDB.count, by: step) {
            let t = Double(frames) * Double(i + 1) / 16
            let out = Double(start) + (decks?.outgoing.songFrames(t) ?? t)
            let into = decks?.incoming.songFrames(t) ?? t
            guard let a = Analysis.relativeDB(in: outgoingCells, at: out, interval: outStep),
                  let b = Analysis.relativeDB(in: incomingCells, at: into, interval: inStep) else { return 0 }
            let outgoing = a + gainDB[gainDB.count - 1 - i]
            let incoming = b + gainDB[i]
            worst = max(worst, -combinedDB(outgoing, incoming))
        }
        return min(3, max(0, (worst - 9) / 12))
    }

    /// Give a fading outro and a slow build more time together only if the extra overlap fills a dip.
    static func overlap(target: Double, limit: Double, tail: Analysis, intro: Analysis, voices: Voices, rate: Double) -> Double {
        guard let after = voices.quietTail, let before = voices.firstSung,
              voices.known, tail.hasEnergy, intro.hasEnergy else { return target }
        // Keep each singer above half gain and leave the same safe space between their words.
        let maximum = min(limit, target * 2, 3 * min(after, before))
        guard target + rate <= maximum else { return target }
        func cost(_ length: Double) -> Double {
            let count = Int(length)
            return energyCost(tail: tail, intro: intro, start: tail.frames - count, frames: count, decks: nil)
        }
        let original = cost(target)
        guard original > 0.25 else { return target }
        let middle = min(maximum, target * 1.5)
        let penalty = cost(middle)
        if maximum > middle, penalty > 0, cost(maximum) < min(penalty, original - 0.25) { return maximum }
        return penalty < original - 0.25 ? middle : target
    }

    /// Both songs' power against the quieter one's loud level at playback gain, for weighing many drops on one pair
    struct DropLevels {
        // A hole is 9 dB down, two beats clash within 8 dB of each other and 12 of the loud level
        private static let quiet = 0.126, near = 6.31, heard = 0.063

        private let outgoing: [Double], incoming: [Double]
        private let outStep: Double, inStep: Double
        private let build: Double, rate: Double, opening: Double
        /// Both songs keep a beat, so the two can clash
        private let clashes: Bool

        init?(tail: Analysis, intro: Analysis, rate: Double, gainRatio: Float, opening: Double, clashes: Bool) {
            guard let out = tail.energy, let into = intro.energy, tail.energyInterval > 0, intro.energyInterval > 0 else { return nil }
            let louder = tail.levelChange(into: intro, gainRatio: gainRatio) ?? 0
            func powers(_ cells: Data, _ gain: Double) -> [Double] { cells.map { pow(10, (Double($0) * 0.5 - 100 + gain) / 10) } }
            (outgoing, incoming) = (powers(out, max(-louder, 0)), powers(into, max(louder, 0)))
            (outStep, inStep) = (tail.energyInterval, intro.energyInterval)
            (build, self.rate, self.opening, self.clashes) = (min(intro.build, maxSeconds * rate), rate, opening, clashes)
        }

        private static func power(_ cells: [Double], at frame: Double, step: Double) -> Double {
            let position = min(max(frame / step - 0.5, 0), Double(cells.count - 1))
            let cell = Int(position)
            let next = cells[min(cell + 1, cells.count - 1)]
            return cells[cell] + (next - cells[cell]) * (position - Double(cell))
        }

        /// Seconds of hole, each 10 dB deeper counting as one more, and a quarter of any clash with a little for length.
        /// Stops at `limit`
        func cost(_ drop: (landing: Double, at: Double, wash: Double), below limit: Double) -> (hole: Double, rest: Double) {
            let (start, frames, step) = (drop.landing - drop.at, drop.at + drop.wash, rate / 4)
            let rise = min(drop.at, opening)
            var (hole, rest) = (0.0, 0.02 * frames / rate)
            // On past the wash until the incoming has built
            for frame in stride(from: 0, to: max(frames, build + step), by: step) {
                if hole + rest >= limit { break }
                let up = frame < rise ? sin(.pi / 2 * frame / rise) : 1
                let down = frame <= drop.at ? 1 : frame < frames ? cos(.pi / 2 * (frame - drop.at) / drop.wash) : 0
                let into = Self.power(incoming, at: frame, step: inStep) * up * up
                let out = Self.power(outgoing, at: start + frame, step: outStep) * down * down
                if out + into < Self.quiet { hole += 0.25 * (-0.9 - log10(max(out + into, 1e-10))) }
                if clashes, min(out, into) > Self.heard, max(out, into) < Self.near * min(out, into) { rest += 0.25 * 0.25 }
            }
            return (hole, rest)
        }
    }
}
