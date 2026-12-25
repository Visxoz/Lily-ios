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
}
