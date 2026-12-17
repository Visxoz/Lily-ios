import Foundation
import Observation
import YTMCore

/// Replay's stats, megabytes, so saved every fifteen minutes or at once off screen
@MainActor @Observable public final class ReplayStore {
    public private(set) var stats = ReplayStats()
    /// Observed separately from `stats` so saving artist portraits never wakes the empty-state wrapper
    public private(set) var isEmpty = true
    /// Lets a view see a change without comparing the stats
    public private(set) var revision = 0
    /// Bumped on load, import, restore or clear, and by a play that drops an old month or lands in last year on
    /// New Year's Eve, so past-year caches survive other live plays
    public private(set) var bulkRevision = 0

    @ObservationIgnored private let store: FileStore
    @ObservationIgnored private let saving = Debounce(after: .seconds(15 * 60))
    /// Until the file is read, saves wait so they never write over it
    @ObservationIgnored private let loader = LockedFileLoader()
    /// Bumped on clear or restore, so an awaiting write never saves stale data over it
    @ObservationIgnored private var replaceGeneration: UInt64 = 0
    /// Most recent month touched by a counted play, so same-month plays skip rollover checks
    @ObservationIgnored private var lastMonth: ReplayMonth?

    init(store: FileStore) {
        self.store = store
    }

    /// Reads once, again if the file was locked before first unlock
    public func load() async {
        let store = store
        // Not after a clear, as the file then holds only plays already in `stats`
        await loader.load {
            await Self.read(store)
        } apply: { [weak self] saved in
            guard let self else { return }
            // Merging into none would lose time held only in month totals
            guard !saved.isEmpty else { return }
            var merged = saved
            // Keeps plays and portraits recorded before the read
            if !stats.isEmpty || stats.hasArtistThumbnails { merged.merge(stats) }
            stats = merged
            isEmpty = merged.isEmpty
            lastMonth = nil
            revision += 1
            bulkRevision += 1
        }
    }

    /// Only the player adds, as plays count, pause or end
    func add(_ track: Track, plays: Int, seconds: Double, startedAt: Date) {
        // Check before mutating `stats`, as `@Observable`'s `_modify` notifies even on a no-op
        guard plays > 0 || Int(seconds.rounded()) > 0 else { return }
        let calendar = Calendar.autoupdatingCurrent
        let month = ReplayMonth(startedAt, calendar: calendar)
        let checkRollover = plays > 0 && month != lastMonth
        let periodsBefore = checkRollover ? stats.periods(now: startedAt, calendar: calendar) : nil
        guard stats.add(track, plays: plays, seconds: seconds, at: startedAt, calendar: calendar) else { return }
        if plays > 0 { lastMonth = month }
        if isEmpty != stats.isEmpty { isEmpty = stats.isEmpty }
        revision += 1
        let rolledOver = periodsBefore.map { $0 != stats.periods(now: startedAt, calendar: calendar) } ?? false
        // A play before midnight on New Year's Eve updates the previous year, and a rollover drops an old month
        if rolledOver || calendar.component(.year, from: startedAt) != calendar.component(.year, from: .now) {
            bulkRevision += 1
        }
        // A waiting write takes this change too
        guard !saving.isPending else { return }
        saving.schedule { [weak self] in self?.write() }
    }

    /// Saves resolved artist portraits without invalidating period caches or milestones
    public func storeArtistThumbnails(_ thumbnails: [String: String]) {
        guard !thumbnails.isEmpty else { return }
        let updates = stats.newArtistThumbnails(thumbnails)
        guard !updates.isEmpty, stats.applyArtistThumbnails(updates) else { return }
        guard !saving.isPending else { return }
        saving.schedule { [weak self] in self?.write() }
    }

    /// Another app's plays with the songs found for them, false when nothing was new, nil while the file is locked
    public func add(_ history: ListeningHistory, songs: [ImportRow: Track]) async -> Bool? {
        await load()
        guard loader.loaded else { return nil }
        while !Task.isCancelled {
            let (start, stats) = (revision, stats)
            let added = await Self.adding(history, songs: songs, to: stats)
            guard !Task.isCancelled else { return nil }
            // A play or clear meanwhile means adding again to what's there now
            guard revision == start else { continue }
            guard var added else { return false }
            // Keep portraits resolved while the import ran off-main
            if self.stats.hasArtistThumbnails { added.mergeArtistThumbnails(from: self.stats) }
            self.stats = added
            isEmpty = added.isEmpty
            lastMonth = nil
            revision += 1
            bulkRevision += 1
            saving.cancel()
            write()
            return true
        }
        return nil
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
        guard !loader.loaded else { return store.save(stats, to: .replay) }
        let generation = replaceGeneration
        Task { [weak self] in
            guard let self else { return }
            await load()
            guard replaceGeneration == generation else { return }
            if loader.loaded {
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
        return loader.loaded ? stats : nil
    }

    /// A backup's in place of these, saved at once
    func restore(_ backup: ReplayStats) {
        replace(with: backup)
        store.save(stats, to: .replay)
    }

    /// Drops any read or write still to come, so neither brings the old stats back
    private func replace(with new: ReplayStats) {
        replaceGeneration &+= 1
        saving.cancel()
        loader.markLoaded()
        stats = new
        isEmpty = new.isEmpty
        lastMonth = nil
        revision += 1
        bulkRevision += 1
    }

    /// Nil while the file is locked, empty for none or one set aside
    @concurrent
    private static func read(_ store: FileStore) async -> ReplayStats? {
        // Set aside rather than saved over, it may hold years of plays
        store.loadSettingAside(ReplayStats.self, from: .replay, or: ReplayStats())
    }
}
