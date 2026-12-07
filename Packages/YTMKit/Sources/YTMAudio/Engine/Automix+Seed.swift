import Foundation

/// The grid the beat model's beats and downbeats seed, picked from its logits as Beat This! picks them
extension Automix {
    /// The beat model's grid in seconds from its window's start, between beats, one beat, and the first downbeat of a
    /// bar of four should its bars agree, and where it heard its beats
    struct Seed: Sendable, Equatable {
        let period: Double
        let beat: Double
        let downbeat: Double?
        let times: [Double]

        /// In frames at `rate`, its window starting `start` frames into the meter's, nil unless enough of the beats it
        /// heard fall in the meter's `frames`, so a stretch without them isn't given its grid
        func beats(rate: Double, from start: Double, within frames: Int) -> Beats? {
            guard times.count(where: { (0..<Double(frames)).contains(start + $0 * rate) }) >= Automix.minBeats else { return nil }
            return Beats(period: period * rate, first: start + beat * rate, downbeat: downbeat.map { start + $0 * rate })
        }
    }

    /// A peak tops the logits this many frames either side
    private static let peakFrames = 3
    /// How far a gap between beats may sit from a whole number of median gaps, as a share of one, and the share of gaps
    /// that must, missed beats counting
    private static let gapSpread = 0.1
    private static let steadyGaps = 0.75
    /// The share of those gaps that must be one beat, so swing gives no grid
    private static let singleGaps = 0.6
    /// The share of downbeats that must fall on the same beat of the bar, how many times the next beat's, and the
    /// fewest that must, for a bar of four
    private static let barShare = 0.6
    private static let barLead = 2
    private static let minDownbeats = 5

    /// The model's grid from its beat and downbeat logits, nil unless enough beats keep to a steady gap
    static func seed(beats: [Float], downbeats: [Float]) -> Seed? {
        let found = peaks(beats).map { $0 / BeatMel.framesPerSecond }
        guard found.count >= minBeats else { return nil }
        let gaps = zip(found.dropFirst(), found).map { $0 - $1 }
        var median = gaps.sorted()[gaps.count / 2]
        // The beats a gap spans, nil unless near a whole number of them
        func span(_ gap: Double) -> Double? {
            let step = (gap / median).rounded()
            return step > 0 && abs(gap - step * median) <= gapSpread * median ? step : nil
        }
        // Two beat gaps pull the median long, so it is taken again over one beat gaps
        let single = gaps.filter { span($0) == 1 }.sorted()
        guard !single.isEmpty else { return nil }
        median = single[single.count / 2]
        let spans = gaps.map(span)
        let steady = spans.count { $0 != nil }
        guard Double(steady) >= steadyGaps * Double(gaps.count),
              Double(spans.count { $0 == 1 }) >= singleGaps * Double(steady) else { return nil }
        // Each beat's number, a missed beat counted, a peak dropped unless in a run of two spanning gaps
        func spanned(_ i: Int) -> Bool { spans.indices.contains(i) && spans[i] != nil }
        var (times, numbers) = ([Double](), [Double]())
        for (i, time) in found.enumerated() where spanned(i - 1) && (spanned(i - 2) || spanned(i)) || spanned(i) && spanned(i + 1) {
            let step = times.last.map { ((time - $0) / median).rounded() } ?? 0
            guard times.isEmpty || step > 0 else { continue }
            times.append(time)
            numbers.append((numbers.last ?? 0) + step)
        }
        let (k, t) = (numbers.reduce(0, +) / Double(numbers.count), times.reduce(0, +) / Double(times.count))
        var (cov, variance) = (0.0, 0.0)
        for (number, time) in zip(numbers, times) {
            cov += (number - k) * (time - t)
            variance += (number - k) * (number - k)
        }
        let period = cov / variance
        guard period > 0 else { return nil }
        let beat = t - period * k
        // Each downbeat on its nearest beat of the grid, once, so one where a beat was missed still counts right
        let bars = Set(peaks(downbeats).map { Int((($0 / BeatMel.framesPerSecond - beat) / period).rounded()) })
        var onBeat = [0, 0, 0, 0]
        for bar in bars {
            onBeat[(bar % 4 + 4) % 4] += 1
        }
        let phase = onBeat.indices.max { onBeat[$0] < onBeat[$1] } ?? 0
        let agree = onBeat[phase] >= minDownbeats && Double(onBeat[phase]) >= barShare * Double(bars.count)
            && onBeat[phase] >= barLead * onBeat.sorted()[2]
        return Seed(period: period, beat: beat, downbeat: agree ? beat + Double(phase) * period : nil, times: times)
    }

    /// Frames whose logit is over 0 and the highest of the `peakFrames` either side, neighbours merged to their mean as
    /// Beat This! merges them, each lone one then placed between frames by a parabola through its logits
    static func peaks(_ logits: [Float]) -> [Double] {
        let n = logits.count
        var merged: [(mean: Double, count: Double)] = []
        for i in 0..<n where logits[i] > 0 && logits[i] == logits[max(i - peakFrames, 0)...min(i + peakFrames, n - 1)].max() {
            if let last = merged.last, Double(i) - last.mean <= 1 {
                let count = last.count + 1
                merged[merged.count - 1] = (last.mean + (Double(i) - last.mean) / count, count)
            } else {
                merged.append((Double(i), 1))
            }
        }
        return merged.map { peak in
            let i = Int(peak.mean)
            // A merged run already sits between its frames
            guard peak.count == 1, i > 0, i < n - 1 else { return peak.mean }
            let (before, at, after) = (Double(logits[i - 1]), Double(logits[i]), Double(logits[i + 1]))
            let curve = before - 2 * at + after
            return curve < 0 ? Double(i) + min(max((before - after) / (2 * curve), -0.5), 0.5) : Double(i)
        }
    }
}
