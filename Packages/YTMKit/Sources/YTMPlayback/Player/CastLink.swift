import Foundation
import YTMCore

/// A Cast device playing in the phone's place
public struct Casting: Equatable, Sendable {
    public let device: CastDevice
    /// False while it connects, or joins again after the connection dropped
    public internal(set) var connected = false
    /// Nil until the device says
    public internal(set) var volume: CastVolume?
}

/// A song the receiver still needs, `reused` when it was sent before and is still fresh
struct CastPending: Sendable {
    let entry: Int
    let video: String
    let title: String
    let reused: CastLink.Sent?
    let resolve: @Sendable () async throws -> CastItem
}

/// The open session and what the receiver holds, never observed
struct CastLink {
    /// A song sent, by the queue entry it came from
    struct Sent: Sendable {
        let entry: Int
        /// The song's video, as picking another version keeps its entry
        let video: String
        let item: CastItem
        let resolved = ContinuousClock.now
        /// Refused by the receiver, so it's resolved afresh next time
        var failed = false

        func reusable(for video: String) -> Bool {
            !failed && self.video == video && .now - resolved < StreamPrefetcher.freshFor
        }
    }

    let session: CastSession
    var listening: Task<Void, Never>?
    var loading: Task<Void, Never>?
    var syncing: Task<Void, Never>?
    /// The queue changed mid-sync, so it syncs again after
    var resync = false
    /// What the receiver holds, in its order
    var sent: [Sent] = []
    /// Resolved for a load that never reached the receiver, reused by the next
    var spare: [Sent] = []
    /// Entries no receiver can play, left out
    var skipped: Set<Int> = []
    /// The entry last loaded or jumped to, until the receiver says it plays it, so late word on the one before is ignored
    var expecting: Int?
    /// The entry the receiver last said it plays, which a jump can't restart
    var confirmed: Int?
    /// Echoes of levels from before the finger last moved would drag the bar back
    var volumeSetAt: ContinuousClock.Instant?
    /// The last seek until the receiver reports near it, as statuses sent before it took the seek would drag the bar back
    var seeked: (at: ContinuousClock.Instant, to: Double)?
    /// Play or pause pressed while rejoining, sent once joined
    var wanted: Bool?
    var state = CastMediaStatus.State.idle
    var position = 0.0
    var reportedAt = ContinuousClock.now

    /// Where the receiver has got to, run on from its last report while it plays
    var now: Double {
        state == .playing ? position + (ContinuousClock.now - reportedAt).seconds : position
    }

    mutating func hold(at position: Double, _ state: CastMediaStatus.State) {
        self.position = position
        self.state = state
        reportedAt = .now
    }
}
