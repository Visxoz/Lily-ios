import Foundation

package struct JamClock: Sendable {
    private static let origin = ContinuousClock.now
    private var offset: Int64?
    private var best: Int64 = .max

    package static var ticks: Int64 {
        let elapsed = origin.duration(to: .now).components
        return elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
    }

    mutating func reset(seed: Int64? = nil, at now: Int64) {
        best = .max
        if let seed, seed >= 0, now >= 0 {
            offset = seed - now
        }
    }

    mutating func sample(sent: Int64, received: Int64, relay: Int64) {
        guard sent >= 0, received >= sent, relay >= 0 else { return }
        let trip = received - sent
        guard trip <= 1_000, trip < best else { return }
        best = trip
        offset = relay - (sent + trip / 2)
    }

    func relayTime(at now: Int64) -> Int64? {
        guard let offset, now >= 0 else { return nil }
        let (time, overflow) = now.addingReportingOverflow(offset)
        return overflow ? .max : max(0, time)
    }
}

package struct JamBucket: Sendable {
    private let capacity: Int64
    private let interval: Int64
    private var credit: Int64
    private var last: Int64 = 0

    package init(burst: Int64, everyMs: Int64) {
        interval = everyMs
        capacity = burst * interval
        credit = capacity
    }

    package mutating func take(at now: Int64) -> Bool {
        guard now >= last else { return false }
        credit = min(capacity, credit + min(capacity, now - last))
        last = now
        guard credit >= interval else { return false }
        credit -= interval
        return true
    }
}

/// Keeps a rolling minute so a burst can't straddle two windows
package struct JamMinute: Sendable {
    let limit: Int
    private var times: [Int64] = []
    private var oldest = 0

    package init(_ limit: Int) {
        self.limit = max(1, limit)
    }

    package var nextMs: Int64 {
        guard times.count == limit else { return 0 }
        return min(Int64.max - 60_000, times[oldest]) + 60_000
    }

    package mutating func accept(at now: Int64) -> Bool {
        guard now >= nextMs else { return false }
        if times.count < limit {
            times.append(now)
        } else {
            times[oldest] = now
            oldest = (oldest + 1) % limit
        }
        return true
    }

    /// Keep a slow lookup's place until a full minute after the song starts
    package mutating func postponeLatest(to now: Int64) {
        guard !times.isEmpty else { return }
        let latest = oldest == 0 ? times.count - 1 : oldest - 1
        if now > times[latest] { times[latest] = now }
    }
}
