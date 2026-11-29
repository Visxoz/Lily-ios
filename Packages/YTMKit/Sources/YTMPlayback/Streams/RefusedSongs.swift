import Foundation
import YTMCore

/// Songs YouTube refused for good, kept an hour so a queue skips them with the same reason rather than asking again
struct RefusedSongs {
    static let keptFor = Duration.seconds(60 * 60)
    static let limit = 100

    private var refusals: [String: (error: YTMError, at: ContinuousClock.Instant)] = [:]
    /// Bumped by `clear`, so a refusal asked for before it, for the old account, is never kept
    private(set) var epoch = 0

    mutating func clear() {
        epoch += 1
        refusals.removeAll()
    }

    func refusal(of id: String, at now: ContinuousClock.Instant = .now) -> YTMError? {
        refusals[id].flatMap { now - $0.at < Self.keptFor ? $0.error : nil }
    }

    /// Drops those expired, and the oldest when full
    mutating func insert(_ id: String, _ error: YTMError, at now: ContinuousClock.Instant = .now) {
        refusals = refusals.filter { now - $0.value.at < Self.keptFor }
        if refusals.count >= Self.limit, let oldest = refusals.min(by: { $0.value.at < $1.value.at })?.key {
            refusals[oldest] = nil
        }
        refusals[id] = (error, now)
    }

    mutating func remove(_ id: String) {
        refusals[id] = nil
    }
}
