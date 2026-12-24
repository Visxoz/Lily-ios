import Foundation
import YTMAudio
import YTMCore

/// Automix's analyses by cache key, so a replayed song isn't analysed again, the least recently used dropped past the limit
struct AutomixMemory: Codable, Sendable {
    static let limit = 2000
    /// Balances the KB every save writes against megabytes every so many songs
    static let recentLimit = 64

    private struct File: Codable, Sendable {
        /// Its size, as YouTube may encode a song afresh under the same key
        let bytes: Int64
        var used: Date
        let analyses: AutomixAnalyses
    }

    private var files: [String: File] = [:]
    /// Used or changed since the last whole save
    private var recent: Set<String> = []

    init() {}

    /// One by one, so an entry that won't read loses only itself
    init(from decoder: any Decoder) throws {
        files = try decoder.singleValueContainer().decode([String: Readable<File>].self).compactMapValues(\.value)
        trim()
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(files)
    }

    /// Marks them used, nil for another file under the key
    mutating func analyses(for key: String, bytes: Int64, now: Date = .now) -> AutomixAnalyses? {
        guard files[key]?.bytes == bytes else { return nil }
        use(key, at: now)
        return files[key]?.analyses
    }

    /// Only changes to the analysis warrant rewriting the cache.
    mutating func keep(_ analyses: AutomixAnalyses, for key: String, bytes: Int64, now: Date = .now) -> Bool {
        guard bytes > 0 else { return false }
        let kept: AutomixAnalyses
        if let existing = files[key], existing.bytes == bytes {
            kept = analyses.merged(with: existing.analyses)
            if kept == existing.analyses {
                use(key, at: now)
                return false
            }
        } else {
            kept = analyses
        }
        files[key] = File(bytes: bytes, used: now, analyses: kept)
        recent.insert(key)
        trim()
        return true
    }

    private mutating func use(_ key: String, at now: Date) {
        files[key]?.used = now
        recent.insert(key)
    }

    /// The few to save beside the whole file, nil once so many are due that it's written again
    mutating func takeRecent() -> AutomixMemory? {
        guard recent.count < Self.recentLimit else {
            recent = []
            return nil
        }
        var part = AutomixMemory()
        for key in recent { part.files[key] = files[key] }
        return part
    }

    /// Later uses win, so a list left from before the whole file was last written changes nothing
    mutating func merge(_ saved: AutomixMemory) {
        for (key, file) in saved.files where files[key].map({ $0.used < file.used }) ?? true {
            files[key] = file
            recent.insert(key)
        }
        trim()
    }

    private mutating func trim() {
        while files.count > Self.limit, let oldest = files.min(by: { $0.value.used < $1.value.used })?.key {
            files[oldest] = nil
        }
    }
}

extension PlayerController {
    /// Debounced, as a blend brings one song's tail and the next one's intro together
    func keepAnalyses(_ analyses: AutomixAnalyses, for key: String, bytes: Int64) {
        guard automix?.keep(analyses, for: key, bytes: bytes) == true else { return }
        automixSaving.schedule { [weak self] in self?.saveAutomix() }
    }

    func saveAutomix() {
        if let recent = automix?.takeRecent() {
            store.save(recent, to: .recentAutomix)
        } else if let automix {
            store.save(automix, to: .automix)
        }
    }

    /// Only with Automix on, read again on return should the file have been locked at launch
    public func loadAutomix() async {
        guard settings.value.automix else { return }
        await automixLoader.load { [store] in
            await Self.readAutomix(store)
        } apply: { [weak self] in
            self?.automix = $0
        }
    }

    /// Nil while the file is locked, so nothing saves over it
    @concurrent
    static func readAutomix(_ store: FileStore) async -> AutomixMemory? {
        guard var memory = store.loadUnlessLocked(AutomixMemory.self, from: .automix, or: AutomixMemory()),
              let recent = store.loadUnlessLocked(AutomixMemory.self, from: .recentAutomix, or: AutomixMemory())
        else { return nil }
        memory.merge(recent)
        return memory
    }
}
