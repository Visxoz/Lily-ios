import Foundation
import YTMAudio
import YTMCore

/// Automix's analyses by cache key, so a replayed song isn't analysed again, the least recently used dropped past the limit
struct AutomixMemory: Codable, Sendable {
    static let limit = 2000

    private struct File: Codable, Sendable {
        /// Its size, as YouTube may encode a song afresh under the same key
        let bytes: Int64
        var used: Date
        let analyses: AutomixAnalyses
    }

    private var files: [String: File] = [:]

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
        files[key]?.used = now
        return files[key]?.analyses
    }

    /// Only changes to the analysis warrant rewriting the cache.
    mutating func keep(_ analyses: AutomixAnalyses, for key: String, bytes: Int64, now: Date = .now) -> Bool {
        guard bytes > 0 else { return false }
        let kept: AutomixAnalyses
        if let existing = files[key], existing.bytes == bytes {
            kept = analyses.merged(with: existing.analyses)
            if kept == existing.analyses {
                files[key]?.used = now
                return false
            }
        } else {
            kept = analyses
        }
        files[key] = File(bytes: bytes, used: now, analyses: kept)
        trim()
        return true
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
        if let automix { store.save(automix, to: .automix) }
    }

    /// Read again on return should the file have been locked at launch
    public func loadAutomix() async {
        guard automix == nil, !automixReading else { return }
        automixReading = true
        defer { automixReading = false }
        automix = await Self.readAutomix(store)
    }

    /// Nil while the file is locked, so nothing saves over it
    @concurrent
    static func readAutomix(_ store: FileStore) async -> AutomixMemory? {
        store.loadUnlessLocked(AutomixMemory.self, from: .automix, or: AutomixMemory())
    }
}
