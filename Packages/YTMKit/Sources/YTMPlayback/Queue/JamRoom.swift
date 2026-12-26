import YTMCore

struct JamOrigin: Equatable, Sendable {
    let room: UInt32
    let slot: UInt8
}

struct JamRoom {
    struct Changes {
        var songs: JamMinute
        var edits: JamMinute
    }

    private struct Guest {
        var connected = false
        // Half of what everyone shares, so no one guest can use it all up
        var changes = Changes(songs: JamMinute(10), edits: JamMinute(4))
        var lookups = JamMinute(10)
        // Each one costs the host three messages from the budget everyone shares
        var resyncs = JamBucket(burst: 3, everyMs: 5_000)
    }

    /// Songs a guest may have waiting, also written out in the guest's toast
    static let songsPerGuest = 5

    private let id = UInt32.random(in: .min ... .max)
    private var guests: [UInt8: Guest] = [:]
    // An edit sends seven guests two messages each, more would hold up play and pause behind them
    private var changes = Changes(songs: JamMinute(20), edits: JamMinute(8))
    private(set) var window: [JamEntry] = []
    private(set) var revision: UInt32 = 0
    private var last: JamState?

    mutating func approve(_ slot: UInt8) -> Bool {
        guard slot != 0, guests[slot] == nil, guests.count < 7 else { return false }
        guests[slot] = Guest()
        return true
    }

    mutating func connected(_ slot: UInt8, _ connected: Bool) -> Bool {
        guard guests[slot] != nil else { return false }
        guests[slot]?.connected = connected
        return true
    }

    mutating func remove(_ slot: UInt8) {
        guests[slot] = nil
    }

    func origin(_ slot: UInt8) -> JamOrigin { JamOrigin(room: id, slot: slot) }

    func credit(_ entry: Queue<Track>.Entry) -> UInt8 {
        guard let origin = entry.jamOrigin, origin.room == id else { return 0 }
        return origin.slot
    }

    func allows(_ slot: UInt8) -> Bool { guests[slot]?.connected == true }

    /// Nil when the action is allowed
    mutating func check(
        _ action: JamAction, from slot: UInt8, against entry: UInt32, current: UInt32?,
        permissions: JamPermissions, at now: Int64
    ) -> JamRefusal? {
        guard allows(slot), var guest = guests[slot] else { return .permission }
        defer { guests[slot] = guest }
        switch action {
        case .resync:
            guard guest.resyncs.take(at: now) else { return .limit }
        case .add:
            guard permissions.contains(.add) else { return .permission }
            // A made-up ID never reaches the queue, so its limits can't stop a guest sending more
            guard guest.lookups.accept(at: now) else { return .limit }
        case .jump(let target):
            guard permissions.contains(.control) else { return .permission }
            guard window.contains(where: { $0.entryID == target }) else { return .stale }
        case .remove(let target), .move(let target, _):
            guard permissions.contains(.edit) else { return .permission }
            let left = window.drop { $0.entryID != current }
            guard left.dropFirst().contains(where: { $0.entryID == target }) else { return .stale }
            if case .move(_, let anchor) = action {
                guard anchor != target, left.contains(where: { $0.entryID == anchor }) else { return .stale }
            }
        default:
            guard permissions.contains(.control) else { return .permission }
            guard current == entry else { return .stale }
        }
        return nil
    }

    /// Only once a request is sure to apply. The guest's own limit is read first, so neither is used when the other refuses.
    mutating func take(_ kind: WritableKeyPath<Changes, JamMinute>, from slot: UInt8, at now: Int64) -> Bool {
        guard var own = guests[slot]?.changes, now >= own[keyPath: kind].nextMs,
              changes[keyPath: kind].accept(at: now), own[keyPath: kind].accept(at: now) else { return false }
        guests[slot]?.changes = own
        return true
    }

    func refusal(for id: String, from slot: UInt8, queue: Queue<Track>) -> JamRefusal? {
        var own = 0
        var total = 0
        let start = (queue.currentIndex ?? -1) + 1
        for entry in queue.entries[start...] {
            if entry.item.id == id { return .duplicate }
            let source = credit(entry)
            if source != 0 { total += 1 }
            if source == slot { own += 1 }
            if own >= Self.songsPerGuest || total >= 50 { return .limit }
        }
        return nil
    }

    /// Keep the window when advancing within it, the player only needs a new playhead
    mutating func update(_ entries: [JamEntry], fresh: Bool = false) -> Bool {
        if !fresh, let first = entries.first, let index = window.firstIndex(where: { $0.entryID == first.entryID }) {
            let remaining = window[index...]
            if entries.starts(with: remaining), entries.count == remaining.count || (remaining.count >= 6 && window.count == JamMessage.queueLimit) {
                return false
            }
        }
        guard window != entries else { return false }
        window = entries
        revision &+= 1
        return true
    }

    /// Compare the two playheads at the same instant, even if the relay clock changed
    mutating func changed(_ state: JamState) -> Bool {
        if let last, last.queueRev == state.queueRev, last.entryID == state.entryID, last.playing == state.playing {
            let delta = Int64(state.positionMs) - Int64(last.positionMs)
            let elapsed = state.playing ? state.atRelayMs - last.atRelayMs : 0
            if (delta - 100...delta + 100).contains(elapsed) { return false }
        }
        last = state
        return true
    }
}
