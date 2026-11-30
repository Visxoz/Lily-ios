import Foundation
import Observation
import YTMCore

/// Replay's stats, megabytes of them, so saved every fifteen minutes or at once off screen
@MainActor @Observable public final class ReplayStore {
    public private(set) var stats = ReplayStats()
    /// Lets a view see a change without comparing the stats
    public private(set) var revision = 0

    @ObservationIgnored private let store: FileStore
    @ObservationIgnored private let saving = Debounce(after: .seconds(15 * 60))
    @ObservationIgnored private var loading: Task<Void, Never>?

    init(store: FileStore) {
        self.store = store
    }

    /// Reads once, later calls wait for the first
    func load() async {
        if loading == nil {
            let store = store
            loading = Task { [weak self] in
                guard var saved = await Self.read(store), let self else { return }
                // Keeps plays recorded before the read
                saved.merge(stats)
                stats = saved
                revision += 1
            }
        }
        await loading?.value
    }

    /// Only the player adds, as plays count, pause or end
    func add(_ track: Track, plays: Int, seconds: Double, startedAt: Date) {
        guard stats.add(track, plays: plays, seconds: seconds, at: startedAt, calendar: .autoupdatingCurrent) else { return }
        revision += 1
        // A waiting write takes this change too
        guard !saving.isPending else { return }
        saving.schedule { [weak self] in
            guard let self else { return }
            store.save(stats, to: .replay)
        }
    }

    /// Writes waiting changes, as on leaving the foreground
    func saveNow() {
        saving.flush { store.save(stats, to: .replay) }
    }

    public func clear() {
        saving.cancel()
        stats = ReplayStats()
        revision += 1
        store.remove(.replay)
    }

    @concurrent
    private static func read(_ store: FileStore) async -> ReplayStats? {
        let stats = store.load(ReplayStats.self, from: .replay)
        // Kept from the next save, it may hold years of plays
        if stats == nil { store.setAside(.replay) }
        return stats
    }
}
