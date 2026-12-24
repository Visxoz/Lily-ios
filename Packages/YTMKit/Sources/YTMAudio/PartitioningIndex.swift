extension RandomAccessCollection where Index == Int {
    /// The first index whose element matches, by binary search, so every element after it must match too
    func partitioningIndex(where matches: (Element) -> Bool) -> Int {
        var (low, high) = (startIndex, endIndex)
        while low < high {
            let mid = low + (high - low) / 2
            if matches(self[mid]) {
                high = mid
            } else {
                low = mid + 1
            }
        }
        return low
    }
}
