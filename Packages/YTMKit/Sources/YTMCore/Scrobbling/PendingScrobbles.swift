extension ScrobbleService {
    /// Plays a service has yet to accept, oldest first, kept on disk.
    struct Pending: Codable, Sendable {
        /// Last.fm's most per request; ListenBrainz takes more.
        static let batchSize = 50
        /// A fortnight of heavy listening, as Last.fm refuses older plays.
        static let limit = 3000

        private(set) var plays: [Play] = []
        /// The account the plays were heard under, so they never go to another that connects after its access was
        /// revoked.
        private(set) var account: String?
        /// Only one batch goes out at a time, after a relaunch everything still on disk needs sending
        private var inFlight = 0
        private enum CodingKeys: String, CodingKey {
            case plays, account
        }

        var isEmpty: Bool { plays.isEmpty }

        mutating func push(_ play: Play) {
            if plays.count >= Self.limit {
                let dropped = plays.count - Self.limit + 1
                plays.removeFirst(dropped)
                inFlight = max(0, inFlight - dropped)
            }
            plays.append(play)
        }

        mutating func clear() {
            plays.removeAll()
            inFlight = 0
        }

        /// Drops any plays heard under another account.
        mutating func hold(for account: String) {
            guard self.account != account else { return }
            if self.account != nil { clear() }
            self.account = account
        }

        mutating func beginBatch(one: Bool) -> [Play] {
            inFlight = min(plays.count, one ? 1 : Self.batchSize)
            return Array(plays.prefix(inFlight))
        }

        /// Two plays can have identical details, only the ones we actually sent can go
        mutating func finishBatch() {
            plays.removeFirst(inFlight)
            inFlight = 0
        }
    }
}
