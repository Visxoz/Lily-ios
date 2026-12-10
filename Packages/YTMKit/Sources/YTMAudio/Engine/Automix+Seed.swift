/// The grid the beat model's beats and downbeats seed, picked from its logits as Beat This! picks them
extension Automix {
    /// The beats and downbeats the beat model heard, in seconds from its window's start, the beats off the whole
    /// window's grid dropped should it keep to one, and their gap, so a span numbers its beats as the window does
    struct Seed: Sendable {
        let times: [Double]
        let downbeats: [Double]
        let gap: Double?

        /// The grid of its beats in the meter's `frames`, in frames at `rate`, its window starting `start` frames into
        /// the meter's, as the tempo can change over the window, nil unless they keep to one over enough of the span
        func beats(rate: Double, from start: Double, within frames: Int) -> Beats? {
            guard frames > 0 else { return nil }
            let span = 0..<Double(frames)
            guard let grid = Automix.grid(times.filter { span.contains(start + $0 * rate) }, downbeats, gap: gap),
                  grid.offset <= Automix.maxOffset, let first = grid.times.first, let last = grid.times.last,
                  (last - first + grid.period) * rate >= Automix.minCover * Double(frames) else { return nil }
            return Beats(period: grid.period * rate, beat: start + grid.beat * rate, downbeat: grid.downbeat.map { start + $0 * rate })
        }
    }

    /// A peak tops the logits this many frames either side
    private static let peakFrames = 3
    /// How far a gap between beats may sit from a whole number of median gaps, as a share of one, and the share of gaps
    /// that must, missed beats counting
    private static let gapSpread = 0.1
    private static let steadyGaps = 0.75
    /// The share of those gaps that must be one beat, else every other beat is kept as the model heard off beats too,
    /// which leaves swing no grid
    private static let singleGaps = 0.6
    /// How far the beats may stray from the grid of the whole window in beats, so a drifting tempo gives none
    private static let maxStray = 0.1
    /// The furthest a beat may lie off the grid of a span in seconds, as a tempo ramp strays little on average
    private static let maxOffset = 0.08
    /// The share of the meter's span its beats there must stretch across, first to last, for it to get their grid
    private static let minCover = 0.4
    /// The share of downbeats that must fall on the same beat of the bar, how many times the next beat's, and the
    /// fewest that must, for a bar of four
    private static let barShare = 0.6
    private static let barLead = 2
    private static let minDownbeats = 5

    /// The model's beats and downbeats from its logits, nil should they be too few or drift from the window's grid
    static func seed(beats: [Float], downbeats: [Float]) -> Seed? {
        let found = peaks(beats).map { $0 / BeatMel.framesPerSecond }
        let downs = peaks(downbeats).map { $0 / BeatMel.framesPerSecond }
        // Over the whole window, as a span's few beats hide a drift
        let whole = grid(found, downs)
        guard found.count >= minBeats, (whole?.drift ?? 0) <= maxStray else { return nil }
        return Seed(times: whole?.times ?? found, downbeats: downs, gap: whole?.gap)
    }

    /// The grid `found` keeps to in seconds, its bar should `downbeats` agree, the beats on it before off beats go and
    /// their `gap`, their stray in beats on average and furthest in seconds, nil unless enough keep a steady gap
    static func grid(_ found: [Double], _ downbeats: [Double], gap: Double? = nil, halvedFromFast: Bool = false)
        -> (period: Double, beat: Double, downbeat: Double?, times: [Double], gap: Double, drift: Double, offset: Double)? {
        guard found.count >= minBeats else { return nil }
        let gaps = zip(found.dropFirst(), found).map { $0 - $1 }
        var median = gap ?? gaps.sorted()[gaps.count / 2]
        // The beats a gap spans, nil unless near a whole number of them
        func span(_ gap: Double) -> Double? {
            let step = (gap / median).rounded()
            return step > 0 && abs(gap - step * median) <= gapSpread * median ? step : nil
        }
        // Two beat gaps pull the median long, so it is taken again over one beat gaps
        if gap == nil {
            let single = gaps.filter { span($0) == 1 }.sorted()
            guard !single.isEmpty else { return nil }
            median = single[single.count / 2]
        }
        let spans = gaps.map(span)
        let steady = spans.count { $0 != nil }
        guard Double(steady) >= steadyGaps * Double(gaps.count) else { return nil }
        // Each beat's number, a missed beat counted, a peak dropped unless in a run of two spanning gaps
        func spanned(_ i: Int) -> Bool { spans.indices.contains(i) && spans[i] != nil }
        var (times, numbers) = ([Double](), [Double]())
        for (i, time) in found.enumerated() where spanned(i - 1) && (spanned(i - 2) || spanned(i)) || spanned(i) && spanned(i + 1) {
            let step = times.last.map { ((time - $0) / median).rounded() } ?? 0
            guard times.isEmpty || step > 0 else { continue }
            times.append(time)
            numbers.append((numbers.last ?? 0) + step)
        }
        guard times.count >= minBeats, let fitted = fit(times.count, { (numbers[$0], times[$0], 1) }) else { return nil }
        var period = fitted.period
        let beat = fitted.anchor
        // Off beats heard about as often as not, or a tempo past the onsets' fastest, keep every other beat, those the
        // downbeats fall on else those heard most
        let fast = period < 60 / maxBPM
        if Double(spans.count { $0 == 1 }) < singleGaps * Double(steady) || fast {
            var parity = [0, 0]
            // Only its own, as a bar of another length elsewhere in the window moves the parity
            let near = (times[0] - period / 2)...(times[times.count - 1] + period / 2)
            for downbeat in downbeats where near.contains(downbeat) {
                parity[Int(((downbeat - beat) / period).rounded()) & 1] += 1
            }
            if parity[0] == parity[1] {
                for number in numbers { parity[Int(number) & 1] += 1 }
            }
            let kept = parity[1] > parity[0] ? 1 : 0
            var halved = grid(zip(times, numbers).filter { Int($0.1) & 1 == kept }.map(\.0), downbeats, halvedFromFast: fast)
            // Every beat heard, so a span can vote for itself
            halved?.times = times
            halved?.gap = median
            return halved
        }
        var (squares, offset) = (0.0, 0.0)
        for (number, time) in zip(numbers, times) {
            let off = beat + number * period - time
            squares += off * off
            offset = max(offset, abs(off))
        }
        // A tempo under the onsets' slowest doubled, every beat still on it
        while period > 60 / minBPM { period /= 2 }
        let drift = (squares / Double(times.count)).squareRoot() / period
        // Each downbeat in this span on its nearest beat of the grid, once, so outside metre changes never sway it
        let near = (times[0] - period / 2)...(times[times.count - 1] + period / 2)
        let bars = Set(downbeats.lazy.filter { near.contains($0) }.map { Int((($0 - beat) / period).rounded()) })
        var onBeat = [0, 0, 0, 0]
        for bar in bars {
            onBeat[(bar % 4 + 4) % 4] += 1
        }
        func enough(_ count: Int, against next: Int) -> Bool {
            let unanimous = count == minDownbeats - 1 && count == bars.count
            return (count >= minDownbeats || unanimous) && Double(count) >= barShare * Double(bars.count) && count >= barLead * next
        }
        let phase = onBeat.indices.max { onBeat[$0] < onBeat[$1] } ?? 0
        var downbeat: Double?
        if enough(onBeat[phase], against: onBeat.sorted()[2]) {
            downbeat = beat + Double(phase) * period
        } else if halvedFromFast {
            // Fast 4/4 tracks halved into half time put downbeats every two beats, splitting across a parity pair
            let (even, odd) = (onBeat[0] + onBeat[2], onBeat[1] + onBeat[3])
            let (strong, weak) = even >= odd ? (even, odd) : (odd, even)
            if enough(strong, against: weak) {
                let picked = even >= odd ? (onBeat[0] >= onBeat[2] ? 0 : 2) : (onBeat[1] >= onBeat[3] ? 1 : 3)
                downbeat = beat + Double(picked) * period
            }
        }
        return (period, beat, downbeat, times, median, drift, offset)
    }

    /// Frames whose logit is over 0 and the highest of the `peakFrames` either side, neighbours merged to their mean as
    /// Beat This! merges them, each lone one then placed between frames by a parabola through its logits
    static func peaks(_ logits: [Float]) -> [Double] {
        let n = logits.count
        var merged: [(start: Int, end: Int)] = []
        for i in 0..<n where logits[i] > 0 && logits[i] == logits[max(i - peakFrames, 0)...min(i + peakFrames, n - 1)].max() {
            if let last = merged.last, i - last.end <= 1 {
                merged[merged.count - 1].end = i
            } else {
                merged.append((i, i))
            }
        }
        return merged.map { peak in
            // A merged plateau already sits at its midpoint
            guard peak.start == peak.end, peak.start > 0, peak.start < n - 1 else {
                return Double(peak.start + peak.end) / 2
            }
            let i = peak.start
            return Double(i) + vertex(Double(logits[i - 1]), Double(logits[i]), Double(logits[i + 1]))
        }
    }

    /// Where a parabola through three even points peaks, from the middle one and within half a step
    static func vertex<T: BinaryFloatingPoint>(_ before: T, _ at: T, _ after: T) -> T {
        let curve = before - 2 * at + after
        return curve < 0 && curve.isFinite ? min(max((before - after) / (2 * curve), -0.5), 0.5) : 0
    }
}
