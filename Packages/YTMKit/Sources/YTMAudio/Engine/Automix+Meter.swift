import Accelerate
import Foundation

extension Automix {
    /// Measures each hop's energy as frames are decoded, so no samples are kept
    struct Meter {
        /// Filter coefficients are shared across copies; each meter keeps its own delays.
        private final class BandSetups: @unchecked Sendable {
            let low: vDSP_biquad_Setup
            let high: vDSP_biquad_Setup

            init?(rate: Double) {
                func make(_ hz: Double) -> vDSP_biquad_Setup? {
                    let c = Double(Lows.pole(hz: hz, rate: rate))
                    return vDSP_biquad_CreateSetup([c, 0, 0, c - 1, 0, c, 0, 0, c - 1, 0], 2)
                }
                guard let low = make(bassHz) else { return nil }
                guard let high = make(highHz) else {
                    vDSP_biquad_DestroySetup(low)
                    return nil
                }
                (self.low, self.high) = (low, high)
            }

            deinit {
                vDSP_biquad_DestroySetup(low)
                vDSP_biquad_DestroySetup(high)
            }
        }

        // Only the two common rates persist. Unusual file rates expire with their last meter.
        private static let bands44100 = BandSetups(rate: 44_100)
        private static let bands48000 = BandSetups(rate: 48_000)

        /// Keeps each batch around 16 KiB so it fits in L1 cache without huge scratch buffers
        private static let maxBatchSamples = 4_096

        private let rate: Double
        private let hop: Int
        private let invHop: Float
        private let setups: BandSetups?
        private(set) var frames = 0
        /// Value-typed delay buffers (2 * 2 + 2 = 6 floats each) so copying a meter never shares filter state
        private var lowDelay: (Float, Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0, 0)
        private var highDelay: (Float, Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0, 0)
        /// Running sums of each hop's energy, whole, bass and highs, so a stretch's mean is two lookups, in Double so
        /// a quiet stretch after a loud one keeps its precision
        private var all: [Double] = [0]
        private var low: [Double] = [0]
        private var high: [Double] = [0]
        /// Buffers partial hops so `vDSP_svesq` reduces identical hop-sized blocks regardless of chunking
        private var pending: [Float]
        /// Reusable batch filter buffer so decoded chunks run one `vDSP_biquad` pass instead of one per hop
        private var scratch: [Float] = []
        private var inHop = 0

        init(rate: Double, frames capacity: Int) {
            self.rate = rate
            hop = max(Int(rate) / hopsPerSecond, 1)
            invHop = 1 / Float(hop)
            setups = switch rate {
            case 44_100: Self.bands44100
            case 48_000: Self.bands48000
            default: BandSetups(rate: rate)
            }
            pending = [Float](repeating: 0, count: hop)
            all.reserveCapacity(capacity / hop + 1)
            low.reserveCapacity(capacity / hop + 1)
            high.reserveCapacity(capacity / hop + 1)
        }

        private static func flush(_ delay: UnsafeMutablePointer<Float>) {
            let limit = Automix.denormal
            for i in 0..<6 {
                let v = abs(delay[i])
                if !(v >= limit && v < .infinity) { delay[i] = 0 }
            }
        }

        /// Feeds pre-mixed mono samples so `Track.Meters` only downmixes each decoded chunk once
        mutating func add(mono: UnsafePointer<Float>, count: Int) {
            guard count > 0 else { return }
            let hop = self.hop
            if inHop + count < hop {
                pending.withUnsafeMutableBufferPointer { dst in
                    guard let base = dst.baseAddress else { return }
                    (base + inHop).update(from: mono, count: count)
                }
                inHop += count
                frames += count
                return
            }
            let maxBatchHops = max(Self.maxBatchSamples / hop, 1)
            let batchCap = min(maxBatchHops, (inHop + count) / hop) * hop
            if scratch.count < batchCap {
                scratch = [Float](repeating: 0, count: batchCap)
            }
            var (lowDelay, highDelay, inHop) = (self.lowDelay, self.highDelay, self.inHop)
            let (invHop, setups) = (self.invHop, self.setups)
            let n = vDSP_Length(hop)
            var all = self.all
            var low = self.low
            var high = self.high
            // Move arrays out of `self` during the batch so COW never copies and exclusivity stays local
            (self.all, self.low, self.high) = ([], [], [])
            let needed = all.count + (inHop + count) / hop
            if all.capacity < needed {
                all.reserveCapacity(needed)
                low.reserveCapacity(needed)
                high.reserveCapacity(needed)
            }
            scratch.withUnsafeMutableBufferPointer { scratchBuf in
                guard let buf = scratchBuf.baseAddress else { return }
                withUnsafeMutablePointer(to: &lowDelay) { lowRaw in
                    withUnsafeMutablePointer(to: &highDelay) { highRaw in
                        lowRaw.withMemoryRebound(to: Float.self, capacity: 6) { lowPtr in
                            highRaw.withMemoryRebound(to: Float.self, capacity: 6) { highPtr in
                                func processBatch(_ src: UnsafePointer<Float>, hops batchHops: Int) {
                                    @inline(__always)
                                    func accumulate(_ data: UnsafePointer<Float>, into target: inout [Double]) {
                                        var sum = target[target.count - 1]
                                        for h in 0..<batchHops {
                                            var energy: Float = 0
                                            vDSP_svesq(data + h * hop, 1, &energy, n)
                                            if energy.isFinite { sum += Double(energy * invHop) }
                                            target.append(sum)
                                        }
                                    }
                                    let samples = vDSP_Length(batchHops * hop)
                                    accumulate(src, into: &all)
                                    // A failed setup only silences the bands, so level and hop indices stay whole
                                    if let setups {
                                        vDSP_biquad(setups.low, lowPtr, src, 1, buf, 1, samples)
                                        Self.flush(lowPtr)
                                        accumulate(buf, into: &low)
                                        vDSP_biquad(setups.high, highPtr, src, 1, buf, 1, samples)
                                        Self.flush(highPtr)
                                        // vDSP_vsub(B, A, C) sets C = A - B, so buf becomes src minus its low-pass, the highs
                                        vDSP_vsub(buf, 1, src, 1, buf, 1, samples)
                                        accumulate(buf, into: &high)
                                    } else {
                                        low.append(contentsOf: repeatElement(low[low.count - 1], count: batchHops))
                                        high.append(contentsOf: repeatElement(high[high.count - 1], count: batchHops))
                                    }
                                }

                                var done = 0
                                if inHop > 0 {
                                    let run = hop - inHop
                                    pending.withUnsafeMutableBufferPointer { dst in
                                        guard let base = dst.baseAddress else { return }
                                        (base + inHop).update(from: mono, count: run)
                                        processBatch(UnsafePointer(base), hops: 1)
                                    }
                                    done += run
                                    inHop = 0
                                }
                                while count - done >= hop {
                                    let batchHops = min((count - done) / hop, maxBatchHops)
                                    processBatch(mono + done, hops: batchHops)
                                    done += batchHops * hop
                                }
                                let remaining = count - done
                                if remaining > 0 {
                                    pending.withUnsafeMutableBufferPointer { dst in
                                        guard let base = dst.baseAddress else { return }
                                        base.update(from: mono + done, count: remaining)
                                    }
                                    inHop = remaining
                                }
                            }
                        }
                    }
                }
            }
            (self.all, self.low, self.high) = (all, low, high)
            (self.lowDelay, self.highDelay, self.inHop) = (lowDelay, highDelay, inHop)
            frames += count
        }

        /// `seed` is the beat model's grid in frames from the meter's first, already on the onsets, kept with its bar or
        /// none, the voice and tone kept with it
        func analysis(frames: Int, seed: Beats?, voice: Voice?, tone: Tone?) -> Analysis {
            let frames = min(frames, self.frames)
            let hops = frames / hop
            return Analysis(
                frames: frames, hop: hop, level: smooth(all, hops),
                // Strictly, so silence carries none
                beats: seed ?? beats(frames: frames, seed: nil),
                bass: low[hops] > bassShare * all[hops], voice: voice, tone: tone
            )
        }

        /// The beat in the first `frames`, the seed's moved onto the onsets else theirs alone with the bar from the bass
        func beats(frames: Int, seed: Beats?, seedRate: Double? = nil) -> Beats? {
            let hops = min(frames, self.frames) / hop
            let (onsets, hits) = Automix.onsetsAndHits(all: all, low: low, high: high, hops: hops, collectHits: seed == nil)
            if let seed {
                // A late meter may use resampled audio while the grid stays in native frames.
                let h = seedRate.map { Double(hop) * ($0 / rate) } ?? Double(hop)
                let moved = Automix.phased(onsets, (seed.period / h, seed.first / h)).map { $0.anchor * h - seed.first } ?? 0
                return Beats(period: seed.period, beat: seed.first + moved, downbeat: seed.downbeat.map { $0 + moved }, source: seed.source)
            }
            let h = Double(hop)
            return Automix.beats(onsets, hits, hopRate: rate / h).map { grid in
                Beats(period: grid.period * h, first: grid.anchor * h, downbeat: downbeat(hits, grid).map { $0 * h })
            }
        }
    }
}
