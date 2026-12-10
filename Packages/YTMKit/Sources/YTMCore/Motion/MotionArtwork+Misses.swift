import Foundation
import os

/// Persisted negative lookups so artless songs and albums aren't re-queried across launches
extension MotionArtwork {
    /// Confirmed misses kept across launches so artless songs and albums aren't re-queried on relaunch
    static let missLimit = 2_000
    static let missTTL: TimeInterval = 14 * 24 * 60 * 60
    /// Coalesces bursts of misses during rapid skipping into one disk write
    static let missSaveDebounce: Duration = .seconds(1)

    func ensureMissesLoaded(now: Date = .now) async {
        guard !missesLoaded else { return }
        let task = missLoadTask ?? Task { [missesFile] in
            await Self.readMisses(from: missesFile, now: now)
        }
        missLoadTask = task
        let loaded = await task.value
        guard !missesLoaded else { return }
        missesLoaded = true
        missLoadTask = nil
        // Insert oldest first so newer misses sit at the most-recently-used end
        for (key, date) in loaded.sorted(by: { $0.value < $1.value }) where misses.peek(key) == nil {
            misses.set(date, for: key)
        }
    }

    func isMissed(_ key: String, now: Date = .now) async -> Bool {
        await ensureMissesLoaded(now: now)
        guard let recorded = misses.peek(key) else { return false }
        guard Self.isFreshMiss(recorded, now: now) else {
            misses.remove(key)
            scheduleMissSave()
            return false
        }
        _ = misses.value(for: key)
        return true
    }

    func recordMiss(_ key: String, now: Date = .now) async {
        await ensureMissesLoaded(now: now)
        // Drop expired entries before LRU eviction discards a fresh one
        if misses.count >= Self.missLimit, misses.peek(key) == nil {
            misses.removeAll { _, date in !Self.isFreshMiss(date, now: now) }
        }
        misses.set(now, for: key)
        scheduleMissSave()
    }

    func clearMiss(_ key: String) {
        guard misses.remove(key) != nil else { return }
        scheduleMissSave()
    }

    func scheduleMissSave() {
        missGeneration += 1
        let generation = missGeneration
        missSaveTask?.cancel()
        let delay = missSaveDelay
        missSaveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.startMissFlush(ifStill: generation)
        }
    }

    private func startMissFlush(ifStill generation: UInt64) {
        guard missGeneration == generation else { return }
        missSaveTask = nil
        startMissFlush()
    }

    private func startMissFlush() {
        guard missSavedGeneration != missGeneration, missSaving == nil else { return }
        missSaving = Task { [weak self] in
            await self?.flushMisses()
        }
    }

    private func flushMisses() async {
        while missSavedGeneration != missGeneration {
            let generation = missGeneration
            let snapshot = missSnapshot()
            let file = missesFile
            await Self.writeMisses(snapshot, to: file)
            missSavedGeneration = generation
            // Let a newer edit settle for its debounce rather than rewriting immediately
            if missSaveTask != nil { break }
        }
        missSaving = nil
    }

    private func missSnapshot() -> [String: Date] {
        misses.keys.reduce(into: [:]) { result, key in
            if let date = misses.peek(key) { result[key] = date }
        }
    }

    /// Cancels any debounce delay and waits for pending miss-cache writes to land on disk
    func flushPendingMisses() async {
        missSaveTask?.cancel()
        missSaveTask = nil
        while true {
            if let saving = missSaving {
                await saving.value
            } else if missSavedGeneration != missGeneration {
                startMissFlush()
            } else {
                return
            }
        }
    }

    private static func isFreshMiss(_ recorded: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(recorded)
        return age >= -3600 && age < missTTL
    }

    @concurrent
    private static func readMisses(from file: URL, now: Date) async -> [String: Date] {
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([String: Date].self, from: data)
        else { return [:] }
        return decoded.filter { isFreshMiss($0.value, now: now) }
    }

    @concurrent
    private static func writeMisses(_ misses: [String: Date], to file: URL) async {
        guard let data = try? JSONEncoder().encode(misses) else { return }
        file.save(data, log: .motion)
    }
}
