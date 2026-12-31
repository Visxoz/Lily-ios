import Foundation
import YTMCore

/// What shuffle spreads apart, so one artist's or album's songs don't bunch.
public protocol Spreadable {
    var shuffleArtist: String { get }
    var shuffleAlbum: String { get }
}

/// Shuffle reorders what comes after the current entry, as YouTube Music does, keeping an artist's and an album's
/// songs apart, and turning it off restores the original order. Smart Shuffle's entries are marked so they can be
/// taken out again.
public struct Queue<Element: Hashable & Sendable & Spreadable>: Sendable {
    public struct Entry: Sendable, Identifiable {
        /// Unique within the queue: a row's identity across edits, as the same item may sit in several entries.
        public let id: Int
        public fileprivate(set) var item: Element
        public fileprivate(set) var isRecommended = false
        /// Put in with Play next or Add to queue, so it outlives a new list
        public fileprivate(set) var isQueued = false
        // Keep the credit with the row through shuffle, edits, Undo and version swaps
        fileprivate(set) var jamOrigin: JamOrigin?
        /// The entry's place in the order shuffling replaced; nil for entries added while shuffled, which
        /// unshuffling keeps behind the entry they followed.
        fileprivate var rank: Int?
    }

    /// Identifies this queue instance so replacing it with a fresh queue never collides on revision
    let id = UUID()
    public private(set) var entries: [Entry] = []
    /// How many entries had a place before shuffling; nil when not shuffled.
    private var unshuffledCount: Int?
    private var generator: Xorshift
    public private(set) var currentIndex: Int?
    /// Bumped whenever entries are added, removed or reordered, so views and Smart Shuffle know when to look again.
    public private(set) var revision = 0
    /// Bumped on in-place item swaps or flag changes that keep `revision`, so session persistence never skips them
    private(set) var contentRevision = 0
    /// The id the next entry added gets, so ids taken between two reads mark the entries added in between.
    private(set) var nextId = 0

    public init() {
        self.init(seed: .random(in: .min ... .max))
    }

    /// A queue whose shuffles are reproducible, for tests.
    init(seed: UInt64) {
        generator = Xorshift(seed: seed)
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }
    public var current: Element? { currentIndex.map { entries[$0].item } }
    public var items: LazyMapCollection<[Entry], Element> { entries.lazy.map(\.item) }

    /// Just past the current entry and the run of queued songs behind it, which shuffling and batches leave be
    var queuedEnd: Int {
        guard let current = currentIndex else { return entries.count }
        return current + 1 + entries[(current + 1)...].prefix(while: \.isQueued).count
    }

    /// A random index below `upperBound` (zero when it is zero), for shuffled starts.
    mutating func randomBelow(_ upperBound: Int) -> Int {
        Int.random(in: 0..<max(upperBound, 1), using: &generator)
    }

    // MARK: Replacing and shuffling

    /// Songs the user queued and hasn't heard yet stay next, behind the new start
    public mutating func set(items: some Sequence<Element>, start: Int, shuffle: Bool) {
        let queued = currentIndex.map { entries[($0 + 1)...].filter(\.isQueued) } ?? []
        defer { keep(queued) }
        entries = []
        entries.reserveCapacity(items.underestimatedCount)
        for item in items { entries.append(entry(item)) }
        currentIndex = entries.isEmpty ? nil : min(max(start, 0), entries.count - 1)
        unshuffledCount = nil
        revision += 1
        guard shuffle else { return }
        rankEntries()
        // Nothing has played yet, so those before the start are shuffled in too.
        if let start = currentIndex {
            entries.insert(entries.remove(at: start), at: 0)
            currentIndex = 0
        }
        shuffleAfterCurrent()
    }

    /// Unranked, so unshuffling keeps them behind the start
    private mutating func keep(_ queued: [Entry]) {
        guard let current = currentIndex, !queued.isEmpty else { return }
        entries.insert(contentsOf: queued.lazy.map {
            var kept = $0
            kept.rank = nil
            return kept
        }, at: current + 1)
    }

    public mutating func setShuffle(_ on: Bool) {
        switch (on, unshuffledCount) {
        case (true, nil):
            rankEntries()
            shuffleAfterCurrent()
            revision += 1
        case (false, let ranked?):
            unshuffle(ranked: ranked)
            revision += 1
        default:
            break
        }
    }

    /// Records the order shuffling replaces.
    private mutating func rankEntries() {
        for index in entries.indices { entries[index].rank = index }
        unshuffledCount = entries.count
    }

    private mutating func shuffleAfterCurrent() {
        let start = queuedEnd
        let upcoming = Array(entries[start...])
        let order = spread(upcoming, indices: Array(upcoming.indices), by: [\.shuffleArtist, \.shuffleAlbum])
        // Queued ones cut off from the run, as by going back, are spread like the list so lose the flag
        for (offset, picked) in order.enumerated() {
            var entry = upcoming[picked]
            entry.isQueued = false
            entries[start + offset] = entry
        }
        // The spread doesn't see the current entry, so its artist may follow it.
        if start > 0,
           let other = entries[start...].firstIndex(where: { $0.item.shuffleArtist != entries[start - 1].item.shuffleArtist }) {
            entries.insert(entries.remove(at: other), at: start)
        }
    }

    /// A random order of `indices` in `source` where each key's items sit evenly apart from a random offset, with a
    /// little jitter, as a plain shuffle bunches them by chance, within a key the next key is spread the same way
    private mutating func spread(_ source: [Entry], indices: [Int], by keys: ArraySlice<KeyPath<Element, String>>) -> [Int] {
        guard let key = keys.first else { return indices.shuffled(using: &generator) }
        // Groups in order of first appearance, as a dictionary's order would make the draws below differ from run
        // to run.
        var index: [String: Int] = [:]
        var groups: [[Int]] = []
        for at in indices {
            let name = source[at].item[keyPath: key]
            if let group = index[name] {
                groups[group].append(at)
            } else {
                index[name] = groups.count
                groups.append([at])
            }
        }
        var placed: [(position: Double, index: Int)] = []
        placed.reserveCapacity(indices.count)
        for group in groups {
            let order = spread(source, indices: group, by: keys.dropFirst())
            let gap = 1 / Double(group.count)
            let offset = Double.random(in: 0..<1, using: &generator)
            for (n, member) in order.enumerated() {
                let jitter = 0.4 * Double.random(in: 0..<1, using: &generator) - 0.2
                placed.append(((Double(n) + offset + jitter) * gap, member))
            }
        }
        placed.sort { $0.position < $1.position }
        return placed.map(\.index)
    }

    /// Each entry that had a place leads a run of the entries added while shuffled that follow it, so those stay
    /// behind the entry they followed and the one playing never jumps to the end.
    private mutating func unshuffle(ranked: Int) {
        var runStarts = [Int](repeating: -1, count: ranked)
        for (index, entry) in entries.enumerated() {
            if let rank = entry.rank { runStarts[rank] = index }
        }
        var restored: [Entry] = []
        restored.reserveCapacity(entries.count)
        var restoredCurrent: Int?
        func appendRun(from start: Int) {
            var index = start
            repeat {
                if index == currentIndex { restoredCurrent = restored.count }
                restored.append(entries[index])
                index += 1
            } while index < entries.count && entries[index].rank == nil
        }
        // Entries added while shuffled ahead of every ranked one have nothing to follow, so they lead.
        if entries.first.map({ $0.rank == nil }) == true { appendRun(from: 0) }
        for start in runStarts where start >= 0 { appendRun(from: start) }
        entries = restored
        currentIndex = restoredCurrent
        unshuffledCount = nil
    }

    private mutating func entry(_ item: Element, recommended: Bool = false, queued: Bool = false) -> Entry {
        defer { nextId &+= 1 }
        return Entry(id: nextId, item: item, isRecommended: recommended, isQueued: queued)
    }

    // MARK: Moving through the queue

    /// The entry `advance` would move to, without moving.
    public func peekNext(user: Bool = false, repeat mode: RepeatMode) -> Element? {
        nextIndex(user: user, repeat: mode).map { entries[$0].item }
    }

    /// Moves to the next entry; `user` skips leave repeat-one. Returns nil at the end of the queue.
    @discardableResult
    public mutating func advance(user: Bool, repeat mode: RepeatMode) -> Element? {
        guard let next = nextIndex(user: user, repeat: mode) else { return nil }
        return play(at: next)
    }

    /// Heard now, so no longer one the user queued, nor carried into a new list
    private mutating func play(at index: Int) -> Element {
        currentIndex = index
        // Up Next holds the array, so even writing false over false would copy the whole queue
        if entries[index].isQueued {
            entries[index].isQueued = false
            contentRevision &+= 1
        }
        return entries[index].item
    }

    func nextIndex(user: Bool, repeat mode: RepeatMode) -> Int? {
        guard let current = currentIndex else { return nil }
        if mode == .one && !user { return current }
        if current + 1 < entries.count { return current + 1 }
        return mode == .off ? nil : 0
    }

    /// Moves to the previous entry, wrapping to the last only with repeat-all.
    @discardableResult
    public mutating func back(repeat mode: RepeatMode) -> Element? {
        guard let current = currentIndex else { return nil }
        let previous = current > 0 ? current - 1 : mode == .all ? entries.count - 1 : 0
        return play(at: previous)
    }

    @discardableResult
    public mutating func jump(to index: Int) -> Element? {
        guard entries.indices.contains(index) else { return nil }
        return play(at: index)
    }

    // MARK: Adding

    /// The user's songs go right after the current entry, next ahead of those already queued and otherwise behind
    /// them, into an empty queue the first becomes current
    public mutating func enqueue(_ items: some Collection<Element>, next: Bool) {
        enqueue(items, next: next, from: nil)
    }

    mutating func enqueue(_ items: some Collection<Element>, next: Bool, from origin: JamOrigin?) {
        guard !items.isEmpty else { return }
        let at = next ? currentIndex.map { $0 + 1 } ?? entries.count : queuedEnd
        var added: [Entry] = []
        added.reserveCapacity(items.count)
        for item in items {
            var new = entry(item, queued: currentIndex != nil || !added.isEmpty)
            new.jamOrigin = origin
            added.append(new)
        }
        entries.insert(contentsOf: added, at: at)
        revision += 1
        if currentIndex == nil { currentIndex = at }
    }

    /// Adds to the end; the first one added to an empty queue becomes current.
    public mutating func append(contentsOf items: some Sequence<Element>) {
        let start = entries.count
        for item in items { entries.append(entry(item)) }
        guard entries.count > start else { return }
        revision += 1
        if currentIndex == nil { currentIndex = start }
    }

    /// While shuffled, the items go in at random among the entries still to play, and go last should shuffle be
    /// turned off; otherwise they are appended.
    public mutating func extend(_ items: some Sequence<Element>) {
        guard var ranked = unshuffledCount else { return append(contentsOf: items) }
        var added: [Entry] = []
        added.reserveCapacity(items.underestimatedCount)
        for item in items {
            var new = entry(item)
            new.rank = ranked
            ranked += 1
            added.append(new)
        }
        unshuffledCount = ranked
        guard !added.isEmpty else { return }
        revision += 1
        // Behind the entries played next or recommended right after the current, which the order doesn't know, so
        // they still play next.
        let after = currentIndex.map { $0 + 1 } ?? 0
        var start = after + entries[after...].prefix { $0.rank == nil || $0.isQueued }.count
        if currentIndex == nil {
            // Only an empty queue has no current; the first becomes it, so the rest go after it.
            entries.insert(added.removeFirst(), at: start)
            currentIndex = start
            start += 1
        }
        mixIn(added, from: start)
    }

    /// Puts `batch` in at random among the entries from `start` in one pass, as an insert each would copy the queue
    /// once per song, and a long playlist arrives in batches of thousands. Each draws a slot before one of those
    /// entries or at the end; those drawing the same slot go in the order drawn, so the batch is spread first: with
    /// few entries left to play, as for a radio added under the last song, most share one slot.
    private mutating func mixIn(_ batch: [Entry], from start: Int) {
        guard !batch.isEmpty else { return }
        let added = spread(batch, indices: Array(batch.indices), by: [\.shuffleArtist, \.shuffleAlbum]).map { batch[$0] }
        let slots = entries.count - start + 1
        var drawn = [[Entry]](repeating: [], count: slots)
        for new in added {
            let artist = new.item.shuffleArtist
            // A few draws for a place not beside the same artist, as spreading again would reorder what is shown.
            var slot = 0
            for _ in 0..<4 {
                slot = randomBelow(slots)
                let at = start + slot
                let left = drawn[slot].last?.item.shuffleArtist ?? (at > 0 ? entries[at - 1].item.shuffleArtist : nil)
                let right = at < entries.count ? entries[at].item.shuffleArtist : nil
                if left != artist && right != artist { break }
            }
            drawn[slot].append(new)
        }
        var merged = Array(entries[..<start])
        merged.reserveCapacity(entries.count + added.count)
        for slot in 0..<slots {
            merged.append(contentsOf: drawn[slot])
            if start + slot < entries.count { merged.append(entries[start + slot]) }
        }
        entries = merged
    }

    /// Each entry's place in the order shuffling replaced, counted within `window`, -1 for one added since. Nil unless
    /// shuffled.
    func unshuffledOrder(in window: Range<Int>) -> [Int]? {
        guard unshuffledCount != nil else { return nil }
        var order = [Int](repeating: -1, count: window.count)
        let ranked = window.compactMap { index in entries[index].rank.map { (rank: $0, index: index) } }
        for (place, entry) in ranked.sorted(by: { $0.rank < $1.rank }).enumerated() {
            order[entry.index - window.lowerBound] = place
        }
        return order
    }

    /// Takes a saved `unshuffledOrder` for the whole queue, so turning shuffle off still restores it. One that doesn't
    /// fit is ignored, as unshuffling by it would lose songs.
    mutating func restore(unshuffledOrder order: [Int]) {
        let places = order.filter { $0 >= 0 }
        guard order.count == entries.count, Set(places) == Set(places.indices) else { return }
        for (index, place) in order.enumerated() { entries[index].rank = place < 0 ? nil : place }
        unshuffledCount = places.count
    }

    // MARK: Smart Shuffle's recommendations

    /// Marks Smart Shuffle's entries and the user's queued ones, as restored from a saved queue
    mutating func mark(recommended: some Sequence<Int>, queued: some Sequence<Int>, suggested: [Int] = []) {
        for index in suggested where entries.indices.contains(index) {
            entries[index].jamOrigin = JamOrigin(room: 0, slot: 0)
        }
        for index in recommended where entries.indices.contains(index) {
            entries[index].isRecommended = true
        }
        for index in queued where entries.indices.contains(index) {
            entries[index].isQueued = true
        }
    }

    /// Puts a recommendation at `index`, which must be after the current entry.
    public mutating func insertRecommended(_ item: Element, at index: Int) {
        guard let current = currentIndex, index > current, index <= entries.count else { return }
        entries.insert(entry(item, recommended: true), at: index)
        revision += 1
    }

    /// Takes out every recommendation but the one playing.
    public mutating func removeRecommended() {
        guard let current = currentIndex else { return }
        remove(keeping: current) { $1.isRecommended }
    }

    // MARK: Editing

    /// Entries taken out with where each was, to put back while the queue is as they left it
    public struct Taken: Sendable {
        fileprivate let entries: [(Int, Entry)]
        fileprivate let revision: Int
        public var count: Int { entries.count }
    }

    /// Removes the entries at `indices`, all but the current one. Nil when none went.
    @discardableResult
    public mutating func removeMany(_ indices: some Sequence<Int>) -> Taken? {
        guard let current = currentIndex else { return nil }
        var drop = [Bool](repeating: false, count: entries.count)
        for index in indices where index != current && drop.indices.contains(index) {
            drop[index] = true
        }
        let removed = drop.indices.compactMap { drop[$0] ? ($0, entries[$0]) : nil }
        guard !removed.isEmpty else { return nil }
        remove(keeping: current) { index, _ in drop[index] }
        return Taken(entries: removed, revision: revision)
    }

    /// Back where they were, the current entry staying current, unless anything edited the queue since
    public mutating func putBack(_ taken: Taken) -> Bool {
        guard taken.revision == revision else { return false }
        // By id, as a song may have ended meanwhile, which edits nothing
        let playing = currentIndex.map { entries[$0].id }
        var merged: [Entry] = []
        merged.reserveCapacity(entries.count + taken.entries.count)
        var rest = entries[...]
        for (at, entry) in taken.entries {
            let before = at - merged.count
            merged.append(contentsOf: rest.prefix(before))
            rest = rest.dropFirst(before)
            merged.append(entry)
        }
        merged.append(contentsOf: rest)
        entries = merged
        currentIndex = playing.flatMap { id in entries.firstIndex { $0.id == id } }
        revision += 1
        return true
    }

    /// Drops every entry but `current` that `drop` picks; the current index follows its entry.
    private mutating func remove(keeping current: Int, where drop: (_ index: Int, _ entry: Entry) -> Bool) {
        var kept = 0
        for index in entries.indices where index == current || !drop(index, entries[index]) {
            if index == current { currentIndex = kept }
            if kept != index { entries.swapAt(kept, index) }
            kept += 1
        }
        guard kept < entries.count else { return }
        entries.removeSubrange(kept...)
        revision += 1
    }

    /// `destination` is an index from before the move, as SwiftUI's `onMove` gives. The current index follows its
    /// entry. Returns whether anything moved.
    @discardableResult
    public mutating func move(fromOffsets offsets: IndexSet, toOffset destination: Int) -> Bool {
        guard let first = offsets.first, let last = offsets.last, last < entries.count,
              (0...entries.count).contains(destination) else { return false }
        // The moved block lands after the entries that stay ahead of the destination, already there nothing moves.
        let count = offsets.count
        let landing = destination - offsets.count(in: 0..<destination)
        guard first != landing || last != landing + count - 1 else { return false }
        let low = min(first, destination)
        let high = max(last + 1, destination)
        let movedCurrent: Int? = currentIndex.map { current in
            if offsets.contains(current) { return landing + offsets.count(in: 0..<current) }
            if current < low || current >= high { return current }
            if current < destination { return current - offsets.count(in: 0..<current) }
            return current + offsets.count(in: current..<entries.count)
        }
        // Contiguous drags rotate in place with zero allocations and zero ARC traffic on shifted entries
        if offsets.rangeView.count == 1 {
            if destination > last {
                entries[first..<(last + 1)].reverse()
                entries[(last + 1)..<destination].reverse()
                entries[first..<destination].reverse()
            } else {
                entries[destination..<first].reverse()
                entries[first..<(last + 1)].reverse()
                entries[destination..<(last + 1)].reverse()
            }
        } else {
            var moved: [Entry] = []
            moved.reserveCapacity(count)
            for range in offsets.rangeView { moved.append(contentsOf: entries[range]) }
            // Compact unselected entries before `destination` left using `swapAt`, leaving moved slots at `landing`
            var write = low
            var cursor = low
            for range in offsets.rangeView {
                let end = min(range.lowerBound, destination)
                if cursor < end {
                    if write != cursor {
                        for index in cursor..<end {
                            entries.swapAt(write, index)
                            write += 1
                        }
                    } else {
                        write = end
                    }
                }
                cursor = min(range.upperBound, destination)
                if range.upperBound >= destination { break }
            }
            if cursor < destination, write != cursor {
                for index in cursor..<destination {
                    entries.swapAt(write, index)
                    write += 1
                }
            }
            // Compact unselected entries from `destination` right using `swapAt`
            var rightWrite = high
            var rightCursor = high
            for range in offsets.rangeView.reversed() {
                let start = max(range.upperBound, destination)
                if start < rightCursor {
                    if rightWrite != rightCursor {
                        var index = rightCursor
                        while index > start {
                            index -= 1
                            rightWrite -= 1
                            entries.swapAt(rightWrite, index)
                        }
                    } else {
                        rightWrite = start
                    }
                }
                rightCursor = max(range.lowerBound, destination)
                if range.lowerBound <= destination { break }
            }
            if destination < rightCursor, rightWrite != rightCursor {
                var index = rightCursor
                while index > destination {
                    index -= 1
                    rightWrite -= 1
                    entries.swapAt(rightWrite, index)
                }
            }
            for (offset, entry) in moved.enumerated() {
                entries[landing + offset] = entry
            }
        }
        currentIndex = movedCurrent
        revision += 1
        settle(landing..<landing + count)
        return true
    }

    /// Moves the entries at `indices` to right after the current entry, which never moves.
    @discardableResult
    public mutating func playNextMany(_ indices: some Sequence<Int>) -> Bool {
        guard let current = currentIndex else { return false }
        let valid = entries.indices
        let picked = IndexSet(indices.lazy.filter { $0 != current && valid.contains($0) })
        guard !picked.isEmpty else { return false }
        // Already next, they still count as picked
        return move(fromOffsets: picked, toOffset: current + 1) || settle((current + 1)..<(current + 1 + picked.count))
    }

    /// Entries landing in the queued run right after the current one join it, Smart Shuffle's too, others leave it,
    /// returns whether any flag changed
    @discardableResult
    private mutating func settle(_ landed: Range<Int>) -> Bool {
        guard let current = currentIndex else { return false }
        var changed = false
        for index in landed where index != current {
            let queued = index > current && (index == current + 1 || entries[index - 1].isQueued)
            changed = changed || entries[index].isQueued != queued || (queued && entries[index].isRecommended)
            entries[index].isQueued = queued
            guard queued else { continue }
            entries[index].isRecommended = false
            // Unranked so unshuffling keeps them behind the current, as keep does
            entries[index].rank = nil
        }
        if changed { contentRevision &+= 1 }
        return changed
    }

    /// Rewrites every item where it is, so the revision stays
    mutating func rewrite(_ change: (Element) -> Element) {
        for index in entries.indices { entries[index].item = change(entries[index].item) }
        contentRevision &+= 1
    }

    /// Keeps the entries' places, so the revision stays. Returns whether any was replaced.
    @discardableResult
    public mutating func replace(where matches: (Element) -> Bool, with item: Element) -> Bool {
        var replaced = false
        for index in entries.indices where matches(entries[index].item) {
            entries[index].item = item
            replaced = true
        }
        if replaced { contentRevision &+= 1 }
        return replaced
    }

    /// Nil when nothing followed the current entry
    @discardableResult
    public mutating func clearUpcoming() -> Taken? {
        guard let current = currentIndex, current + 1 < entries.count else { return nil }
        let removed = Array(zip((current + 1)..., entries[(current + 1)...]))
        entries.removeSubrange((current + 1)...)
        revision += 1
        return Taken(entries: removed, revision: revision)
    }
}

extension Queue where Element: Identifiable {
    /// `enqueue` once each by id, songs already waiting after the current entry are left out, or moved up for
    /// `next`. Returns the items put in.
    public mutating func enqueueUnique(_ items: [Element], next: Bool) -> [Element] {
        var seen = Set<Element.ID>()
        var items = items.filter { seen.insert($0.id).inserted }
        if let current = currentIndex {
            let waiting = (current + 1)..<entries.count
            if next {
                let matches = waiting.filter { seen.contains(entries[$0].item.id) }
                if !matches.isEmpty { removeMany(matches) }
            } else {
                let queued = Set(entries[waiting].lazy.map(\.item.id))
                items.removeAll { queued.contains($0.id) }
            }
        }
        enqueue(items, next: next)
        return items
    }
}

extension Track: Spreadable {
    /// By name, as rows don't all carry the artist's ID.
    public var shuffleArtist: String { artists.first?.name ?? "" }
    public var shuffleAlbum: String { album?.name ?? "" }
}

/// xorshift64: tiny, fast and seedable, so tests can pin a shuffle. Not for anything that needs real randomness.
private struct Xorshift: RandomNumberGenerator, Sendable {
    private var state: UInt64

    /// The state must never be zero, or every output would be.
    init(seed: UInt64) {
        state = seed | 1
    }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}
