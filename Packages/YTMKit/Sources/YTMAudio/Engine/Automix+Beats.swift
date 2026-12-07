import Accelerate
import Foundation

/// Finds an item's level and beat from its hops' energy
extension Automix {
    /// Loudness is judged over half a second, so a lone hit or gap isn't.
    private static let smoothHops = hopsPerSecond / 2
    /// An onset is the last 10 ms rising over the loudest 10 ms of the 80 ms before, so a kick stands out of the
    /// bass held under it, while a held note's ripple never tops its last peak.
    private static let recentHops = hopsPerSecond / 100
    private static let beforeHops = hopsPerSecond * 8 / 100
    /// The least rise that counts, in bels (3 dB), below which noise wavers.
    private static let minRise: Float = 0.3
    /// The most a rise counts for, in bels, so music entering out of a quiet stretch doesn't outweigh every beat.
    private static let maxRise: Float = 1
    /// The tempos searched, and the likeliest, which settles half or double time.
    private static let minBPM = 70.0
    private static let maxBPM = 180.0
    private static let likelyBPM = 120.0
    /// The least correlation of onsets a beat apart, from 0 for noise to 1 for a metronome; the grid's own checks
    /// reject what passes wrongly, so this only spares them noise.
    private static let minPulse = 0.25
    /// Onsets are spread this many hops either side for the tempo, so hits drawn out or a little off still line up.
    private static let spreadHops = 4
    /// How far either side of the autocorrelation's peak the period is sought, as spread hits put it off the lag.
    private static let searchHops = 3
    /// How far either side of the whole-hop lag's anchor each finer period's anchor is sought.
    private static let anchorHops = 8
    /// The stretches, in seconds, each of which must keep to the grid found.
    private static let stretchSeconds = 4.0
    /// How far either side of a beat its onsets are its own, in hops.
    private static let centreHops = 6.0
    /// How far a stretch's beats may fall from the grid on average, in hops, before the period or tempo is off.
    private static let steadyHops = 4.0
    /// How many times more of a stretch's onset must lie near its beats than an even spread would leave there.
    private static let minClarity = 5.5
    /// The share of the onset the stretches keeping to the grid must carry.
    private static let keptShare = 2.0 / 3.0
    /// The share of the beats' onset both thirds between them must carry for the grid to be a beat and a half; a
    /// swung beat fills only one.
    private static let thirds = 0.2
    /// The share of the beats' onset, and of their bass, the off-beats may carry before the grid may be two beats.
    private static let offBeatShare = 0.8
    /// The fewest beats that must sound for a grid to count, the beat model's too
    static let minBeats = 6
    /// How far the onsets may move the beat model's period as a share, and its beats in hops, before its own stands
    private static let seedShare = 0.02
    private static let seedHops = 4.0
    /// How much more bass onset the downbeats must carry than the next likeliest beat of the bar, for a bar to count.
    private static let barClarity = 1.5
    /// -100 dB, which keeps the log of silence finite.
    private static let silentEnergy: Float = 1e-10

    /// A beat's period and its first beat, or anchor, in hops.
    typealias Grid = (period: Double, anchor: Double)

    private static func mean(_ sums: [Double], _ from: Int, _ to: Int) -> Double {
        (sums[to] - sums[from]) / Double(to - from)
    }

    private static func bels(_ energy: Double) -> Float {
        log10(max(Float(energy), silentEnergy))
    }

    private static func total(_ x: some Sequence<Float>) -> Double {
        x.reduce(0) { $0 + Double($1) }
    }

    /// How far hop `i` and those just before rise over the loudest stretch as long before them, from running `sums`:
    /// in bels past `minRise` and up to `maxRise`, and in energy; none this early in.
    static func rise(_ sums: [Double], _ i: Int) -> (bels: Float, energy: Float) {
        let before = i + 1 - recentHops - beforeHops
        guard before >= 0 else { return (0, 0) }
        let from = before + beforeHops
        func energy(_ j: Int) -> Double { sums[j + recentHops] - sums[j] }
        var loudest = 0.0
        for j in before...(from - recentHops) {
            loudest = max(loudest, energy(j))
        }
        let now = energy(from)
        // Per hop, so silence floors where the level's does.
        let width = Double(recentHops)
        let rise = bels(now / width) - bels(loudest / width)
        return (max(min(rise, maxRise) - minRise, 0), Float(max(now - loudest, 0)))
    }

    /// Each of the first `hops` hops' energy averaged over `smoothHops` around it, in dB.
    static func smooth(_ sums: [Double], _ hops: Int) -> [Float] {
        (0..<hops).map { i in
            10 * bels(mean(sums, max(i - smoothHops / 2, 0), min(i + smoothHops / 2, hops)))
        }
    }

    /// The first downbeat of `beats`, in hops: of the bar's four beats, the one whose bass `hits` are clearly the
    /// strongest.
    static func downbeat(_ hits: [Float], _ beats: Grid) -> Double? {
        let bar = (period: 4 * beats.period, anchor: beats.anchor)
        let weights = (0..<4).map { near(hits, bar, Double($0) / 4) }
        let sorted = weights.sorted(by: >)
        guard let beat = weights.firstIndex(of: sorted[0]), sorted[0] > barClarity * sorted[1] else { return nil }
        return beats.anchor + Double(beat) * beats.period
    }

    /// The beat in `onsets` in hops, the comb grid near the likeliest lag fitted through its onsets, narrowed or none
    /// should it hold one and a half or two beats, nil unless the pulse is regular and the stretches keep to it
    static func beats(_ onsets: [Float], _ hits: [Float], hopRate: Double) -> Grid? {
        let n = onsets.count
        let minLag = Int((60 * hopRate / maxBPM).rounded(.down))
        let maxLag = Int((60 * hopRate / minBPM).rounded(.up))
        // Four of the slowest beats at least; and every period searched positive, so `comb` ends.
        guard minLag > searchHops, n >= 4 * maxLag else { return nil }
        let blurred = spread(onsets)
        let average = total(blurred) / Double(n)
        let d = blurred.map { Double($0) - average }
        let power = vDSP.sumOfSquares(d)
        guard power > 0 else { return nil }
        var found: (lag: Int, pulse: Double, score: Double)?
        for lag in minLag...maxLag {
            // Scaled for the shrinking overlap, so long lags aren't penalised.
            let pulse = vDSP.dot(d[..<(n - lag)], d[lag...]) / power * Double(n) / Double(n - lag)
            let octaves = log2(60 * hopRate / Double(lag) / likelyBPM)
            let score = pulse * exp(-0.5 * octaves * octaves)
            // The last of equals, as Windows takes.
            if found.map({ score >= $0.score }) ?? true { found = (lag, pulse, score) }
        }
        guard let (lag, pulse, _) = found, pulse >= minPulse, var beat = grid(onsets, blurred, Double(lag)) else { return nil }
        var on = near(onsets, beat, 0)
        // Onset a third and two thirds between beats makes a beat and a half (3-3-2) or a beat under triplets; only
        // the former finds more bass a beat within.
        if min(near(onsets, beat, 1.0 / 3), near(onsets, beat, 2.0 / 3)) >= thirds * on {
            let perBeat = { (grid: Grid) in near(hits, grid, 0) * grid.period }
            guard let fine = finer(onsets, blurred, beat.period * 2 / 3, minLag), perBeat(fine) > perBeat(beat) else { return nil }
            beat = fine
            on = near(onsets, beat, 0)
        }
        // Off-beats nearly as strong, the bass's too, make it two beats, its phase a toss-up.
        if near(onsets, beat, 0.5) >= offBeatShare * on, near(hits, beat, 0.5) >= offBeatShare * near(hits, beat, 0) {
            guard let fine = finer(onsets, blurred, beat.period / 2, minLag) else { return nil }
            beat = fine
        }
        return steady(onsets, beat, hopRate: hopRate)
    }

    /// The beat model's grid in hops, fitted through `onsets` should they keep to it, its downbeat moved onto the grid
    static func beats(_ onsets: [Float], seed: Grid, downbeat: Double?, hopRate: Double) -> (grid: Grid, downbeat: Double?) {
        // Anchored mid-window, where the fit's anchor is compared with the seed's
        let mid = Double(onsets.count / 2)
        let start = (period: seed.period, anchor: seed.anchor + ((mid - seed.anchor) / seed.period).rounded() * seed.period)
        // The model's own grid stands unless the onsets agree and keep to theirs, as a few beats alone fit astray
        var grid = start
        if let fitted = refit(onsets, start), abs(fitted.period / start.period - 1) <= seedShare,
           abs(fitted.anchor - start.anchor) <= seedHops, steady(onsets, fitted, hopRate: hopRate) != nil {
            grid = fitted
        }
        let found = firstBeat(grid)
        let bar = downbeat.map { downbeat in
            // Counted on the seed's beats from the shared anchor, as the fit's period strays far from it
            let beat = Int(((downbeat - start.anchor) / start.period).rounded())
                + Int(((grid.anchor - found.anchor) / found.period).rounded())
            return found.anchor + Double((beat % 4 + 4) % 4) * found.period
        }
        return (found, bar)
    }

    /// The grid near `lag`, should it be no shorter than `minLag`.
    private static func finer(_ onsets: [Float], _ blurred: [Float], _ lag: Double, _ minLag: Int) -> Grid? {
        lag < Double(minLag) ? nil : grid(onsets, blurred, lag)
    }

    /// The onset of `of` near the beats of `grid`, moved on by `shift` beats.
    private static func near(_ of: [Float], _ grid: Grid, _ shift: Double) -> Double {
        centres(of, (grid.period, grid.anchor + shift * grid.period)).reduce(0) { $0 + $1.mass }
    }

    /// The grid near `lag` gathering the most of `blurred`, fitted through `onsets`.
    private static func grid(_ onsets: [Float], _ blurred: [Float], _ lag: Double) -> Grid? {
        // To a fiftieth of a hop, as a whole-hop lag drifts off the beat over the window. Anchored mid-window, the
        // best anchor barely moves with the period, so it is sought only near the lag's.
        let (mid, reach) = (onsets.count / 2, Int(lag) / 2)
        let (_, rough) = best(blurred, periods: [lag], anchors: (mid - reach)...(mid + reach))
        let periods = (-50 * searchHops...50 * searchHops).map { lag + Double($0) / 50 }
        let (period, anchor) = best(blurred, periods: periods, anchors: (rough - anchorHops)...(rough + anchorHops))
        // The blur that lets the comb find the beat also flattens it over small errors, so the grid is then fitted
        // through where each beat's onsets centre.
        return refit(onsets, (period: period, anchor: Double(anchor)))
    }

    /// `grid` fitted twice through where each beat's onsets centre
    private static func refit(_ onsets: [Float], _ grid: Grid) -> Grid? {
        var grid = grid
        for _ in 0..<2 {
            guard let fitted = fit(centres(onsets, grid)) else { return nil }
            grid = fitted
        }
        return grid
    }

    /// `grid` with its first beat for its anchor, should enough beats sound and the stretches keep to it.
    private static func steady(_ onsets: [Float], _ grid: Grid, hopRate: Double) -> Grid? {
        let n = onsets.count
        // A few hits alone space out a tempo of their own.
        let teeth = centres(onsets, grid)
        let typical = teeth.reduce(0) { $0 + $1.mass } / Double(teeth.count)
        guard teeth.count(where: { $0.mass >= typical / 2 }) >= minBeats else { return nil }
        // A period a little off, or a tempo that wanders, leaves a stretch off the grid; off-beat stretches, as in a
        // breakdown, pass only between ones on the beat.
        let offBeats = centres(onsets, (grid.period, grid.anchor + grid.period / 2))
        let stretches = max(Int((Double(n) / (stretchSeconds * hopRate)).rounded()), 1)
        let share = total(onsets) / Double(2 * stretches)
        var (kept, lost, endsOff) = (0.0, 0.0, false)
        for stretch in 0..<stretches {
            let hops = stretch * n / stretches..<(stretch + 1) * n / stretches
            let mass = total(onsets[hops])
            func keeps(_ teeth: [Tooth], _ anchor: Double) -> Bool {
                var (near, off) = (0.0, 0.0)
                for tooth in teeth where hops.contains(Int(tooth.at)) {
                    near += tooth.mass
                    off += tooth.mass * (tooth.at - (anchor + tooth.k * grid.period))
                }
                return near / mass * grid.period / (2 * centreHops + 1) >= minClarity && abs(off / near) <= steadyHops
            }
            if mass < share {
                continue
            } else if keeps(teeth, grid.anchor) {
                kept += mass
                endsOff = false
            } else if kept > 0, keeps(offBeats, grid.anchor + grid.period / 2) {
                lost += mass
                endsOff = true
            } else {
                return nil
            }
        }
        guard !endsOff, kept >= keptShare * (kept + lost) else { return nil }
        return firstBeat(grid)
    }

    /// `grid` with its first beat for its anchor
    private static func firstBeat(_ grid: Grid) -> Grid {
        let first = grid.anchor.truncatingRemainder(dividingBy: grid.period)
        return (grid.period, first < 0 ? first + grid.period : first)
    }

    /// The period and anchor whose grid gathers the most onset, the last of equals. `periods` is never empty.
    private static func best(_ onsets: [Float], periods: [Double], anchors: ClosedRange<Int>) -> (Double, Int) {
        // Seeded with the first, so it holds even should every score be NaN.
        var found = (score: -Float.infinity, period: periods[0], anchor: anchors.lowerBound)
        for period in periods {
            for anchor in anchors {
                let score = comb(onsets, period, anchor)
                if score >= found.score { found = (score, period, anchor) }
            }
        }
        return (found.period, found.anchor)
    }

    /// The onset gathered by a grid of beats `period` apart through `anchor`.
    private static func comb(_ onsets: [Float], _ period: Double, _ anchor: Int) -> Float {
        let anchor = Double(anchor)
        var k = (-anchor / period).rounded(.up)
        var sum: Float = 0
        while true {
            let at = (anchor + k * period).rounded()
            guard at < Double(onsets.count) else { return sum }
            // From the first beat at or past 0, which rounds no lower than -0.
            sum += onsets[Int(at)]
            k += 1
        }
    }

    /// A grid's beat: its number from the anchor, where its onset within `centreHops` centres, and how much.
    private struct Tooth {
        let k: Double
        let at: Double
        let mass: Double
    }

    /// The beats of a grid that have onset near them.
    private static func centres(_ onsets: [Float], _ grid: Grid) -> [Tooth] {
        let last = Double(onsets.count - 1)
        let (from, to) = ((-grid.anchor / grid.period).rounded(.up), ((last - grid.anchor) / grid.period).rounded(.down))
        // At most a beat a hop, which also keeps `Int(_:)` from trapping on a degenerate grid.
        guard from <= to, to - from <= last else { return [] }
        return (Int(from)...Int(to)).compactMap { k in
            let beat = grid.anchor + Double(k) * grid.period
            let first = max(Int((beat - centreHops).rounded(.up)), 0)
            let final = min(Int((beat + centreHops).rounded(.down)), onsets.count - 1)
            guard first <= final else { return nil }
            var (mass, moment) = (0.0, 0.0)
            for hop in first...final {
                mass += Double(onsets[hop])
                moment += Double(onsets[hop]) * Double(hop)
            }
            return mass > 0 ? Tooth(k: Double(k), at: moment / mass, mass: mass) : nil
        }
    }

    /// The grid through `teeth` by least squares, each weighted by its onset, should two beats or more have onset.
    private static func fit(_ teeth: [Tooth]) -> Grid? {
        var (w, x, y) = (0.0, 0.0, 0.0)
        for tooth in teeth {
            w += tooth.mass
            x += tooth.mass * tooth.k
            y += tooth.mass * tooth.at
        }
        (x, y) = (x / w, y / w)
        var (cov, variance) = (0.0, 0.0)
        for tooth in teeth {
            cov += tooth.mass * (tooth.k - x) * (tooth.at - y)
            variance += tooth.mass * (tooth.k - x) * (tooth.k - x)
        }
        let period = cov / variance
        return variance > 0 && period > 0 ? (period, y - period * x) : nil
    }

    /// Each onset spread over `spreadHops` either side, tapering.
    private static func spread(_ onsets: [Float]) -> [Float] {
        let n = onsets.count
        return (0..<n).map { i in
            var sum: Float = 0
            for j in max(i - spreadHops, 0)..<min(i + spreadHops + 1, n) {
                sum += onsets[j] * Float(spreadHops + 1 - abs(i - j))
            }
            return sum
        }
    }
}
