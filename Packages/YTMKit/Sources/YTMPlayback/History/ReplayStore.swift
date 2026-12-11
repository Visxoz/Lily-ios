import Foundation
import Observation
import YTMCore

/// Replay's stats, megabytes, so saved every fifteen minutes or at once off screen
@MainActor @Observable public final class ReplayStore {
    public private(set) var stats = ReplayStats()
    /// Lets a view see a change without comparing the stats
    public private(set) var revision = 0

    @ObservationIgnored private let store: FileStore
    @ObservationIgnored private let saving = Debounce(after: .seconds(15 * 60))
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Until the file is read, saves wait so they never write over it
    @ObservationIgnored private var loaded = false

    init(store: FileStore) {
        self.store = store
    }

    /// Reads once, again if the file was locked before first unlock
    public func load() async {
        // Not after a clear, as the file then holds only plays already in `stats`
        if loading == nil, !loaded {
            let store = store
            loading = Task { [weak self] in
                let read = await Self.read(store)
                // A clear came during the read
                guard let self, !Task.isCancelled else { return }
                guard var saved = read else {
                    loading = nil
                    return
                }
                loaded = true
                // Merging into none would lose time held only in month totals
                guard !saved.isEmpty else { return }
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
        saving.schedule { [weak self] in self?.write() }
    }

    /// Another app's plays with the songs found for them, false when nothing was new, nil while the file is locked
    public func add(_ history: ListeningHistory, songs: [ImportRow: Track]) async -> Bool? {
        await load()
        guard loaded else { return nil }
        while true {
            let (start, stats) = (revision, stats)
            let added = await Self.adding(history, songs: songs, to: stats)
            // A play or clear meanwhile means adding again to what's there now
            guard revision == start else { continue }
            guard let added else { return false }
            self.stats = added
            revision += 1
            saving.cancel()
            write()
            return true
        }
    }

    @concurrent
    private static func adding(_ history: ListeningHistory, songs: [ImportRow: Track], to stats: ReplayStats) async -> ReplayStats? {
        var stats = stats
        return stats.add(history, songs: songs, calendar: .autoupdatingCurrent) ? stats : nil
    }

    /// Writes waiting changes, as on leaving the foreground
    func saveNow() {
        saving.flush { write() }
    }

    private func write() {
        guard !loaded else { return store.save(stats, to: .replay) }
        Task { [weak self] in
            guard let self else { return }
            await load()
            if loaded {
                store.save(stats, to: .replay)
            } else {
                // Still locked, tried again later
                saving.schedule { [weak self] in self?.write() }
            }
        }
    }

    public func clear() {
        replace(with: ReplayStats())
        store.remove(.replay)
    }

    /// Nil while the file is locked, else what's played so far, unsaved plays too
    func backup() async -> ReplayStats? {
        await load()
        return loaded ? stats : nil
    }

    /// A backup's in place of these, saved at once
    func restore(_ backup: ReplayStats) {
        replace(with: backup)
        store.save(stats, to: .replay)
    }

    /// Drops any read or write still to come, so neither brings the old stats back
    private func replace(with new: ReplayStats) {
        saving.cancel()
        loading?.cancel()
        loading = nil
        loaded = true
        stats = new
        revision += 1
    }

    /// Nil while the file is locked, empty for none or one set aside
    @concurrent
    private static func read(_ store: FileStore) async -> ReplayStats? {
        // Set aside rather than saved over, it may hold years of plays
        store.loadSettingAside(ReplayStats.self, from: .replay, or: ReplayStats())
    }
}
