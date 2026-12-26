import Accelerate

/// Immutable mel filterbank kept in contiguous raw buffers so hot frames avoid array bounds checks
struct FilterBank: @unchecked Sendable {
    private let bins: UnsafePointer<Int>
    private let counts: UnsafePointer<Int>
    private let offsets: UnsafePointer<Int>
    private let weights: UnsafePointer<Float>

    /// Each band's adjacent bins and their weights. Never freed, so keep it in a static.
    init(_ bands: [[(Int, Float)]]) {
        let meta = UnsafeMutablePointer<Int>.allocate(capacity: 3 * bands.count)
        let (bins, counts, offsets) = (meta, meta + bands.count, meta + 2 * bands.count)
        let weights = UnsafeMutablePointer<Float>.allocate(capacity: bands.reduce(0) { $0 + $1.count })
        var offset = 0
        for (index, band) in bands.enumerated() {
            // Kaldi's lowest band covers no bin
            (bins + index).initialize(to: band.first?.0 ?? 0)
            (counts + index).initialize(to: band.count)
            (offsets + index).initialize(to: offset)
            for (_, weight) in band {
                (weights + offset).initialize(to: weight)
                offset += 1
            }
        }
        self.bins = UnsafePointer(bins)
        self.counts = UnsafePointer(counts)
        self.offsets = UnsafePointer(offsets)
        self.weights = UnsafePointer(weights)
    }

    @inline(__always)
    func sum(_ band: Int, over spectrum: UnsafePointer<Float>) -> Float {
        let c = counts[band]
        let s = spectrum + bins[band]
        let w = weights + offsets[band]
        var sum: Float = 0
        // Narrow low-frequency bands cost more in C call overhead than an inline dot product
        if c <= 8 {
            for k in 0..<c { sum += s[k] * w[k] }
        } else {
            vDSP_dotpr(s, 1, w, 1, &sum, vDSP_Length(c))
        }
        return sum
    }
}
