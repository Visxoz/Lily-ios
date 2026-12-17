import Accelerate

/// Finds an item's level and beat from its hops' energy
extension Automix {
    /// Loudness is judged over half a second, so a lone hit or gap isn't
    private static let smoothHops = hopsPerSecond / 2
    /// An onset is the last 10 ms rising over the loudest 10 ms of the 80 ms before, so a kick stands out of the
    /// bass held under it, while a held note's ripple never tops its last peak
    private static let recentHops = hopsPerSecond / 100
    private static let beforeHops = hopsPerSecond * 8 / 100
    /// The least rise that counts in bels, 3 dB, below which noise wavers
    private static let minRise: Float = 0.3
    /// The most a rise counts for, in bels, so music entering out of a quiet stretch doesn't outweigh every beat
    private static let maxRise: Float = 1
    /// The tempos searched, and the likeliest, which settles half or double time
    static let minBPM = 70.0
    static let maxBPM = 180.0
    private static let likelyBPM = 120.0
    /// The least correlation of onsets a beat apart, from 0 for noise to 1 for a metronome, and the grid's own checks
    /// reject what passes wrongly, so this only spares them noise
    private static let minPulse = 0.25
    /// Onsets are spread this many hops either side for the tempo, so hits drawn out or a little off still line up
    private static let spreadHops = 4
    /// Triangle weights for `spread`, `spreadHops` either side
    private static let spreadKernel: [Float] = (0...(2 * spreadHops)).map { Float(spreadHops + 1 - abs($0 - spreadHops)) }
    /// How far either side of the autocorrelation's peak the period is sought, as spread hits put it off the lag
    private static let searchHops = 3
    /// How far either side of the whole-hop lag's anchor each finer period's anchor is sought
    private static let anchorHops = 8
    /// The stretches, in seconds, each of which must keep to the grid found
    private static let stretchSeconds = 4.0
    /// How far either side of a beat its onsets are its own, in hops
    private static let centreHops = 6.0
    /// How far the beat model's grid is moved onto the onsets at most, 40 ms, past the 25 ms or so it lags them
    private static let phaseHops = hopsPerSecond / 25
    /// How many times the mean over those phases the comb's peak must gather, which a song's beat tops and onsets
    /// tied to none fall short of, 2.3 against 1.9 on the probe's nearest pair
    private static let phaseContrast: Float = 2
    /// How far a stretch's beats may fall from the grid on average, in hops, before the period or tempo is off
    private static let steadyHops = 4.0
    /// How many times more of a stretch's onset must lie near its beats than an even spread would leave there
    private static let minClarity = 5.5
    /// The share of the onset the stretches keeping to the grid must carry
    private static let keptShare = 2.0 / 3.0
    /// The share of the beats' onset both thirds between them must carry for the grid to be a beat and a half, as a
    /// swung beat fills only one
    private static let thirds = 0.2
    /// The share of the beats' onset, and of their bass, the off-beats may carry before the grid may be two beats
    private static let offBeatShare = 0.8
    /// The fewest beats that must sound for a grid to count, the beat model's too
    static let minBeats = 6
    /// How much more bass onset the downbeats must carry than the next likeliest beat of the bar, for a bar to count
    private static let barClarity = 1.5
    /// -100 dB, which keeps the log of silence finite
    private static let silentEnergy: Float = 1e-10

    /// A beat's period and its first beat, or anchor, in hops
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

    /// Ratio gates matching `minRise` and `maxRise` in linear power so flat hops skip `log10`
    private static let minRiseRatio = pow(10.0, Double(minRise))
    private static let maxRiseRatio = pow(10.0, Double(maxRise))

    /// Pulls onsets and bass hits out of `hops` in batches, using vDSP for the sliding windows
    static func onsetsAndHits(
        all: [Double], low: [Double], high: [Double], hops: Int, collectHits: Bool
    ) -> (onsets: [Float], hits: [Float]) {
        var onsets = [Float](repeating: 0, count: hops)
        var hits = collectHits ? [Float](repeating: 0, count: hops) : []
        let firstValid = recentHops + beforeHops - 1
        guard hops > firstValid else { return (onsets, hits) }
        let count = hops - firstValid
        let windowLen = beforeHops - recentHops + 1
        let energyCount = hops - recentHops + 1
        let width = Double(recentHops)
        let floor = Double(silentEnergy) * width
        let cap = maxRise - minRise
        withUnsafeTemporaryAllocation(of: Double.self, capacity: energyCount + count) { tmp in
            guard let tmpBase = tmp.baseAddress else { return }
            let bandEnergy = tmpBase
            let bandLoudest = tmpBase + energyCount
            onsets.withUnsafeMutableBufferPointer { onsetsBuf in
                guard let onsetsBase = onsetsBuf.baseAddress else { return }
                let riseDst = onsetsBase + firstValid
                hits.withUnsafeMutableBufferPointer { hitsBuf in
                    let hitsDst = collectHits ? hitsBuf.baseAddress.map { $0 + firstValid } : nil
                    func accumulate(_ sums: [Double], storeHits: Bool) {
                        sums.withUnsafeBufferPointer { ptr in
                            guard let base = ptr.baseAddress else { return }
                            vDSP_vsubD(base, 1, base + recentHops, 1, bandEnergy, 1, vDSP_Length(energyCount))
                        }
                        vDSP_vswmaxD(bandEnergy, 1, bandLoudest, 1, vDSP_Length(count), vDSP_Length(windowLen))
                        for k in 0..<count {
                            let now = bandEnergy[k + beforeHops]
                            let loudest = max(bandLoudest[k], 0)
                            if storeHits, let hitsDst { hitsDst[k] = Float(max(now - loudest, 0)) }
                            let a = max(now, floor)
                            let b = max(loudest, floor)
                            if a <= b * minRiseRatio || !a.isFinite || !b.isFinite { continue }
                            if a >= b * maxRiseRatio {
                                riseDst[k] += cap
                            } else {
                                let delta = log10(Float(a / b))
                                if delta > minRise { riseDst[k] += delta - minRise }
                            }
                        }
                    }
                    accumulate(all, storeHits: false)
                    accumulate(low, storeHits: collectHits)
                    accumulate(high, storeHits: false)
                }
                for i in stride(from: hops - 1, through: firstValid, by: -1) {
                    onsetsBase[i] = max(onsetsBase[i] - onsetsBase[i - 1], 0)
                }
            }
        }
        return (onsets, hits)
    }

    /// Each of the first `hops` hops' energy averaged over `smoothHops` around it, in dB
    static func smooth(_ sums: [Double], _ hops: Int) -> [Float] {
        guard hops > 0 else { return [] }
        let half = smoothHops / 2
        guard hops > smoothHops else {
            return (0..<hops).map { i in
                10 * bels(mean(sums, max(i - half, 0), min(i + half, hops)))
            }
        }
        var out = [Float](repeating: 0, count: hops)
        for i in 0..<half {
            out[i] = 10 * bels(mean(sums, 0, i + half))
        }
        let interior = hops - smoothHops
        var averages = [Double](repeating: 0, count: interior)
        sums.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            vDSP_vsubD(base, 1, base + smoothHops, 1, &averages, 1, vDSP_Length(interior))
        }
        var invWidth = 1 / Double(smoothHops)
        vDSP_vsmulD(averages, 1, &invWidth, &averages, 1, vDSP_Length(interior))
        out.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            let dst = base + half
            vDSP_vdpsp(averages, 1, dst, 1, vDSP_Length(interior))
            var floor = silentEnergy
            vDSP_vthr(dst, 1, &floor, dst, 1, vDSP_Length(interior))
            var one: Float = 1
            vDSP_vdbcon(dst, 1, &one, dst, 1, vDSP_Length(interior), 0)
        }
        for i in (hops - half)..<hops {
            out[i] = 10 * bels(mean(sums, i - half, hops))
        }
        return out
    }

    /// The first downbeat of `beats` in hops, of the bar's four beats the one whose bass `hits` are clearly the
    /// strongest
    static func downbeat(_ hits: [Float], _ beats: Grid) -> Double? {
        let bar = (period: barBeats * beats.period, anchor: beats.anchor)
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
        // Four of the slowest beats at least, and every period searched positive, so `comb` ends
        guard minLag > searchHops, n >= 4 * maxLag else { return nil }
        let blurred = spread(onsets)
        let average = total(blurred) / Double(n)
        let d = blurred.map { Double($0) - average }
        let power = vDSP.sumOfSquares(d)
        guard power > 0 else { return nil }
        var found: (lag: Int, pulse: Double, score: Double)?
        for lag in minLag...maxLag {
            // Scaled for the shrinking overlap, so long lags aren't penalised
            let pulse = vDSP.dot(d[..<(n - lag)], d[lag...]) / power * Double(n) / Double(n - lag)
            let octaves = log2(60 * hopRate / Double(lag) / likelyBPM)
            let score = pulse * exp(-0.5 * octaves * octaves)
            // The last of equals, as Windows takes
            if found.map({ score >= $0.score }) ?? true { found = (lag, pulse, score) }
        }
        guard let (lag, pulse, _) = found, pulse >= minPulse, var beat = grid(onsets, blurred, Double(lag)) else { return nil }
        var on = near(onsets, beat, 0)
        // Onset a third and two thirds between beats makes a beat and a half, 3-3-2, or a beat under triplets;
        // switch to the finer grid if it carries more bass, else keep the beat when bass anchors it off the thirds.
        var bassOn: Double?
        if min(near(onsets, beat, 1.0 / 3), near(onsets, beat, 2.0 / 3)) >= thirds * on {
            let currentBass = near(hits, beat, 0)
            if let fine = finer(onsets, blurred, beat.period * 2 / 3, minLag) {
                let fineBass = near(hits, fine, 0)
                if fineBass * fine.period > currentBass * beat.period {
                    beat = fine
                    on = near(onsets, beat, 0)
                    bassOn = fineBass
                }
            }
            if bassOn == nil {
                guard currentBass > 0, min(near(hits, beat, 1.0 / 3), near(hits, beat, 2.0 / 3)) < thirds * currentBass else { return nil }
                bassOn = currentBass
            }
        }
        // Off-beats nearly as strong, the bass's too, make it two beats, its phase a toss-up
        if near(onsets, beat, 0.5) >= offBeatShare * on, near(hits, beat, 0.5) >= offBeatShare * (bassOn ?? near(hits, beat, 0)) {
            guard let fine = finer(onsets, blurred, beat.period / 2, minLag) else { return nil }
            beat = fine
        }
        return steady(onsets, beat, hopRate: hopRate)
    }

    /// The grid near `lag`, should it be no shorter than `minLag`
    private static func finer(_ onsets: [Float], _ blurred: [Float], _ lag: Double, _ minLag: Int) -> Grid? {
        lag < Double(minLag) ? nil : grid(onsets, blurred, lag)
    }

    /// The onset of `of` near the beats of `grid`, moved on by `shift` beats
    private static func near(_ of: [Float], _ grid: Grid, _ shift: Double) -> Double {
        guard !of.isEmpty else { return 0 }
        let last = Double(of.count - 1)
        let anchor = grid.anchor + shift * grid.period
        let (from, to) = ((-anchor / grid.period).rounded(.up), ((last - anchor) / grid.period).rounded(.down))
        guard from <= to, to - from <= last else { return 0 }
        var sum = 0.0
        for k in Int(from)...Int(to) {
            let beat = anchor + Double(k) * grid.period
            let first = max(Int((beat - centreHops).rounded(.up)), 0)
            let final = min(Int((beat + centreHops).rounded(.down)), of.count - 1)
            guard first <= final else { continue }
            var mass = 0.0
            for hop in first...final { mass += Double(of[hop]) }
            if mass > 0 { sum += mass }
        }
        return sum
    }

    /// The grid near `lag` gathering the most of `blurred`, fitted through `onsets`
    private static func grid(_ onsets: [Float], _ blurred: [Float], _ lag: Double) -> Grid? {
        // To a fiftieth of a hop, as a whole-hop lag drifts off the beat over the window, and anchored mid-window the
        // best anchor barely moves with the period, so it is sought only near the lag's
        let (mid, reach) = (onsets.count / 2, Int(lag) / 2)
        let (_, rough) = best(blurred, periods: [lag], anchors: (mid - reach)...(mid + reach))
        let periods = (-50 * searchHops...50 * searchHops).map { lag + Double($0) / 50 }
        let (period, anchor) = best(blurred, periods: periods, anchors: (rough - anchorHops)...(rough + anchorHops))
        // The blur that lets the comb find the beat also flattens it over small errors, so the grid is then fitted
        // through where each beat's onsets centre
        var grid = (period: period, anchor: Double(anchor))
        for _ in 0..<2 {
            let teeth = centres(onsets, grid)
            guard let fitted = fit(teeth.count, { (teeth[$0].k, teeth[$0].at, teeth[$0].mass) }) else { return nil }
            grid = fitted
        }
        return grid
    }

    /// `grid` moved by no more than `phaseHops` to where its beats' onsets centre, its period kept, nil should too few
    /// beats sound, or their onsets peak at the bound or no clearer than `phaseContrast`
    static func phased(_ onsets: [Float], _ grid: Grid) -> Grid? {
        // The comb first, as a centre straddling a beat and an off-beat hit would split them
        let near = Int(grid.anchor.rounded())
        let blurred = spread(onsets)
        let anchors = (near - phaseHops)...(near + phaseHops)
        var scores = [Float](repeating: 0, count: anchors.count)
        combRange(blurred, grid.period, anchors: anchors, into: &scores)
        // The last of equals, as `best` takes
        guard let peak = scores.indices.reversed().max(by: { scores[$0] < scores[$1] }) else { return nil }
        let (rough, mean) = (anchors.lowerBound + peak, scores.reduce(0, +) / Float(scores.count))
        // One at the bound is likely another onset's, further than the model strays, and onsets tied to no beat, as
        // pads or a crowd, peak somewhere too but barely
        guard abs(rough - near) < phaseHops, scores[peak] > phaseContrast * mean else { return nil }
        let teeth = centres(onsets, (grid.period, Double(rough)))
        guard sound(teeth) else { return nil }
        let (mass, off) = teeth.reduce((0.0, 0.0)) { ($0.0 + $1.mass, $0.1 + $1.mass * ($1.at - $1.k * grid.period)) }
        let bound = Double(phaseHops)
        return (grid.period, grid.anchor + min(max(off / mass - grid.anchor, -bound), bound))
    }

    /// Enough beats carry onset for a grid to count, as a few hits alone space out a tempo of their own
    private static func sound(_ teeth: [Tooth]) -> Bool {
        let typical = teeth.reduce(0) { $0 + $1.mass } / Double(teeth.count)
        return teeth.count(where: { $0.mass >= typical / 2 }) >= minBeats
    }

    /// `grid` with its first beat for its anchor, should enough beats sound and the stretches keep to it
    private static func steady(_ onsets: [Float], _ grid: Grid, hopRate: Double) -> Grid? {
        let n = onsets.count
        let teeth = centres(onsets, grid)
        guard sound(teeth) else { return nil }
        // A period a little off, or a tempo that wanders, leaves a stretch off the grid, and off-beat stretches, as in a
        // breakdown, pass only between ones on the beat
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
    static func firstBeat(_ grid: Grid) -> Grid {
        let first = grid.anchor.truncatingRemainder(dividingBy: grid.period)
        return (grid.period, first < 0 ? first + grid.period : first)
    }

    /// The period and anchor whose grid gathers the most onset, the last of equals, `periods` never empty
    private static func best(_ onsets: [Float], periods: [Double], anchors: ClosedRange<Int>) -> (Double, Int) {
        // Seeded with the first, so it holds even should every score be NaN
        var found = (score: -Float.infinity, period: periods[0], anchor: anchors.lowerBound)
        var scores = [Float](repeating: 0, count: anchors.count)
        for period in periods {
            combRange(onsets, period, anchors: anchors, into: &scores)
            for delta in 0..<scores.count {
                let score = scores[delta]
                if score >= found.score { found = (score, period, anchors.lowerBound + delta) }
            }
        }
        return (found.period, found.anchor)
    }

    /// Gathers comb sums for every contiguous anchor in `anchors` at once, inline for narrow spans and via vDSP for wide ones
    private static func combRange(_ onsets: [Float], _ period: Double, anchors: ClosedRange<Int>, into scores: inout [Float]) {
        let (base, width, n) = (anchors.lowerBound, anchors.count, onsets.count)
        scores.withUnsafeMutableBufferPointer { dst in
            guard let scoresPtr = dst.baseAddress else { return }
            if width <= 32 {
                for d in 0..<width { scoresPtr[d] = 0 }
            } else {
                vDSP_vclr(scoresPtr, 1, vDSP_Length(width))
            }
            guard n > 0, period > 0, period.isFinite else { return }
            onsets.withUnsafeBufferPointer { src in
                guard let onsetsPtr = src.baseAddress else { return }
                var k = ((-Double(anchors.upperBound) - 0.5) / period).rounded(.up)
                while true {
                    let shifted = Double(base) + k * period + 0.5
                    guard shifted < Double(n) else { return }
                    let at0 = Int(shifted.rounded(.down))
                    let dMin = max(0, (shifted == Double(at0) ? 1 : 0) - at0)
                    let dMax = min(width - 1, n - 1 - at0)
                    if dMin <= dMax {
                        let count = dMax - dMin + 1
                        let dst = scoresPtr + dMin
                        let src = onsetsPtr + (at0 + dMin)
                        if count <= 32 {
                            for d in 0..<count { dst[d] += src[d] }
                        } else {
                            vDSP_vadd(dst, 1, src, 1, dst, 1, vDSP_Length(count))
                        }
                    }
                    k += 1
                }
            }
        }
    }

    /// A grid's beat, its number from the anchor, where its onset within `centreHops` centres, and how much
    private struct Tooth {
        let k: Double
        let at: Double
        let mass: Double
    }

    /// The beats of a grid that have onset near them
    private static func centres(_ onsets: [Float], _ grid: Grid) -> [Tooth] {
        let last = Double(onsets.count - 1)
        let (from, to) = ((-grid.anchor / grid.period).rounded(.up), ((last - grid.anchor) / grid.period).rounded(.down))
        // At most a beat a hop, which also keeps `Int(_:)` from trapping on a degenerate grid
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

    /// The rising grid through `count` beats by least squares, each `point` its number, time and weight, should two
    /// beats or more have weight
    static func fit(_ count: Int, _ point: (Int) -> (Double, Double, Double)) -> Grid? {
        var (w, x, y) = (0.0, 0.0, 0.0)
        for i in 0..<count {
            let (k, at, mass) = point(i)
            w += mass
            x += mass * k
            y += mass * at
        }
        guard w > 0 else { return nil }
        (x, y) = (x / w, y / w)
        var (cov, variance) = (0.0, 0.0)
        for i in 0..<count {
            let (k, at, mass) = point(i)
            cov += mass * (k - x) * (at - y)
            variance += mass * (k - x) * (k - x)
        }
        guard variance > 0 else { return nil }
        let period = cov / variance
        return period > 0 ? (period, y - period * x) : nil
    }

    /// Each onset spread over `spreadHops` either side, tapering
    private static func spread(_ onsets: [Float]) -> [Float] {
        let n = onsets.count
        guard n > 0 else { return [] }
        func edge(_ i: Int) -> Float {
            var sum: Float = 0
            for j in max(i - spreadHops, 0)..<min(i + spreadHops + 1, n) {
                sum += onsets[j] * Float(spreadHops + 1 - abs(i - j))
            }
            return sum
        }
        return [Float](unsafeUninitializedCapacity: n) { buffer, count in
            guard let dst = buffer.baseAddress else { return }
            if n > 2 * spreadHops {
                // Interior runs through vDSP_conv with no bounds checks, edges tapering cleanly
                vDSP_conv(onsets, 1, spreadKernel, 1, dst + spreadHops, 1, vDSP_Length(n - 2 * spreadHops), vDSP_Length(spreadKernel.count))
                for i in 0..<spreadHops {
                    dst[i] = edge(i)
                    dst[n - 1 - i] = edge(n - 1 - i)
                }
            } else {
                for i in 0..<n {
                    dst[i] = edge(i)
                }
            }
            count = n
        }
    }
}
