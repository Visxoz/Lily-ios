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
    /// How far from the median gap a gap between beats may be, as a share of it, and the share of gaps that must be
    private static let gapSpread = 0.1
    private static let steadyGaps = 0.75
    /// The share of downbeats that must fall on the same beat of the bar, and the fewest, for a bar of four
    private static let barShare = 0.7
    private static let minDownbeats = 3

    /// The model's grid from its beat and downbeat logits, nil unless enough beats keep to a steady gap
    static func seed(beats: [Float], downbeats: [Float]) -> Seed? {
        let found = peaks(beats).map { $0 / BeatMel.framesPerSecond }
        guard found.count >= minBeats else { return nil }
        let gaps = zip(found.dropFirst(), found).map { $0 - $1 }
        let median = gaps.sorted()[gaps.count / 2]
        let steady = gaps.count(where: { abs($0 - median) <= gapSpread * median })
        guard median > 0, Double(steady) >= steadyGaps * Double(gaps.count) else { return nil }
        // Each beat's number, a missed beat counted, a peak too close to the last dropped
        var (times, numbers) = ([found[0]], [0.0])
        for time in found.dropFirst() {
            let step = ((time - times[times.count - 1]) / median).rounded()
            guard step > 0 else { continue }
            times.append(time)
            numbers.append(numbers[numbers.count - 1] + step)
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
        // Each downbeat on its nearest beat, once, as Beat This! snaps them
        let bars = Set(peaks(downbeats).compactMap { frame in
            let time = frame / BeatMel.framesPerSecond
            return times.indices.min { abs(times[$0] - time) < abs(times[$1] - time) }.map { Int(numbers[$0]) }
        })
        var onBeat = [0, 0, 0, 0]
        for bar in bars {
            onBeat[bar % 4] += 1
        }
        let phase = onBeat.indices.max { onBeat[$0] < onBeat[$1] } ?? 0
        let agree = bars.count >= minDownbeats && Double(onBeat[phase]) >= barShare * Double(bars.count)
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
