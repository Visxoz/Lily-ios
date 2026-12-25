/// Bytes on disk, in one run from the file's start and one from each separate seek
struct HeldBlocks {
    /// Long files sought past their start may play out on the seek run before the prefix, fetched last, arrives
    static let skipPrefixOver: Int64 = 12 << 20
    static let skipPrefixAfter: Int64 = 2 << 20

    /// The file's length, or 0 until a download of unknown length ends.
    var total: Int64
    // Most streams never seek, keep only the prefix and one range per separate seek
    private var prefix: Int64 = 0
    private var runs: [Range<Int64>] = []

    init(total: Int64) {
        self.total = total
    }

    /// First run reaching at least this byte boundary
    private func firstRun(reaching position: Int64) -> Int {
        var low = 0, high = runs.count
        while low < high {
            let mid = low + (high - low) / 2
            if runs[mid].upperBound < position {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    /// The end of the bytes held unbroken from position, or position itself if its byte is missing
    func runEnd(from position: Int64) -> Int64 {
        if position <= prefix { return prefix }
        if let last = runs.last, last.lowerBound <= position { return max(position, last.upperBound) }
        let i = firstRun(reaching: position)
        guard i < runs.count, runs[i].lowerBound <= position else { return position }
        return runs[i].upperBound
    }

    /// Fill from the reader's own byte, wrapping to the first gap once the tail is whole
    func nextRange(readingAt position: Int64) -> Int64? {
        guard total > 0 else { return prefix }
        guard prefix < total else { return nil }
        let byte = min(max(position, 0), total - 1)
        let next = runEnd(from: byte)
        return next < total ? next : prefix
    }

    /// Predict the next request without copying the seek runs into a speculative write
    func nextRange(readingAt position: Int64, afterFilling range: Range<Int64>) -> Int64? {
        let pending = nextRange(readingAt: position)
        guard let pending, range.contains(pending) else { return pending }
        let next = runEnd(from: range.upperBound)
        if total <= 0 || next < total { return next }
        return range.lowerBound <= prefix ? nil : prefix
    }

    /// Where the gap at a missing byte ends, the next one held, else the file's end or `.max` while that's unknown
    func gapEnd(from position: Int64) -> Int64 {
        let i = firstRun(reaching: position + 1)
        if i < runs.count { return runs[i].lowerBound }
        return total > 0 ? total : .max
    }

    /// A write starts at a missing byte and never crosses into bytes already held
    mutating func put(at offset: Int64, count: Int64) {
        guard count > 0 else { return }
        var end = offset + count
        assert(runEnd(from: offset) == offset && end <= gapEnd(from: offset), "a write overlaps held bytes")
        if offset == prefix {
            prefix = end
            if runs.first?.lowerBound == end { prefix = runs.removeFirst().upperBound }
            return
        }
        if let last = runs.last, last.upperBound == offset {
            runs[runs.count - 1] = last.lowerBound..<end
            return
        }
        let i = firstRun(reaching: offset)
        if i < runs.count, runs[i].upperBound == offset {
            if i + 1 < runs.count, runs[i + 1].lowerBound == end {
                end = runs.remove(at: i + 1).upperBound
            }
            runs[i] = runs[i].lowerBound..<end
        } else if i < runs.count, runs[i].lowerBound == end {
            runs[i] = offset..<runs[i].upperBound
        } else {
            runs.insert(offset..<end, at: i)
        }
    }
}
