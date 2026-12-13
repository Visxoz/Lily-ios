import Foundation

/// Deterministic timing helper, runs a 1-iteration smoke pass unless `YTM_BENCH=1`
enum CoreBench {
    static let full = ProcessInfo.processInfo.environment["YTM_BENCH"] == "1"

    struct RNG {
        private var state: UInt64

        init(seed: UInt64 = 0x5EED_CAFE_BABE_1234) {
            state = seed == 0 ? 1 : seed
        }

        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }

        mutating func int(below upper: Int) -> Int {
            Int(next() % UInt64(max(1, upper)))
        }
    }

    struct Report {
        let medianUs: Double
        let p95Us: Double
        let minUs: Double
        let digest: UInt64
    }

    @inline(never)
    static func sink(_ value: UInt64) -> UInt64 {
        value
    }

    @discardableResult
    static func run(
        _ name: String, warmup: Int = 4, samples: Int = 21, batch: Int = 1,
        unit: String = "op", _ body: () throws -> UInt64
    ) rethrows -> Report {
        let warmups = full ? warmup : 0
        let rounds = full ? samples : 1
        let inner = full ? batch : 1
        var digest: UInt64 = 0
        for _ in 0..<warmups {
            for _ in 0..<inner { digest &+= try body() }
        }
        var timings: [Double] = []
        timings.reserveCapacity(rounds)
        let clock = ContinuousClock()
        for _ in 0..<rounds {
            let started = clock.now
            for _ in 0..<inner { digest &+= try body() }
            let elapsed = started.duration(to: clock.now)
            timings.append(microseconds(elapsed) / Double(inner))
        }
        return finish(name, timings: timings, rounds: rounds, inner: inner, unit: unit, digest: sink(digest))
    }

    @discardableResult
    static func runAsync(
        _ name: String, warmup: Int = 3, samples: Int = 15, batch: Int = 1,
        unit: String = "op", _ body: () async throws -> UInt64
    ) async rethrows -> Report {
        let warmups = full ? warmup : 0
        let rounds = full ? samples : 1
        let inner = full ? batch : 1
        var digest: UInt64 = 0
        for _ in 0..<warmups {
            for _ in 0..<inner { digest &+= try await body() }
        }
        var timings: [Double] = []
        timings.reserveCapacity(rounds)
        let clock = ContinuousClock()
        for _ in 0..<rounds {
            let started = clock.now
            for _ in 0..<inner { digest &+= try await body() }
            let elapsed = started.duration(to: clock.now)
            timings.append(microseconds(elapsed) / Double(inner))
        }
        return finish(name, timings: timings, rounds: rounds, inner: inner, unit: unit, digest: sink(digest))
    }

    private static func microseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000_000 + Double(parts.attoseconds) / 1_000_000_000_000
    }

    private static func finish(
        _ name: String, timings: [Double], rounds: Int, inner: Int, unit: String, digest: UInt64
    ) -> Report {
        let sorted = timings.sorted()
        let median = sorted[sorted.count / 2]
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
        let lowest = sorted[0]
        if full {
            let rate = median > 0 ? 1_000_000 / median : 0
            print(
                String(
                    format: "[BENCH] YTMCore/%@ | n=%dx%d | median=%.2f us | p95=%.2f us | min=%.2f us | rate=%.1f %@/s | chk=%llu",
                    name, rounds, inner, median, p95, lowest, rate, unit, digest
                )
            )
        }
        return Report(medianUs: median, p95Us: p95, minUs: lowest, digest: digest)
    }
}
