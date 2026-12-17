/// googlevideo's first answer for a rarely played song can take over half a second, so the likely next item's start
/// is fetched early into the part file its download carries on from.
extension PlaybackEngine {
    struct Warmed {
        let item: AudioItem
        let loader: StreamLoader
        let task: Task<Void, Never>

        func serves(_ other: AudioItem) -> Bool {
            // The next play may share this prefix with a download, keep it in the same account and quality
            !other.url.isFileURL && item.cacheKey == other.cacheKey && item.transfers === other.transfers
                && (item.transfers == nil || item.headers == other.headers)
                && other.matchesFile(at: item.url, length: item.contentLength)
        }
    }

    /// Replaces the last of its kind
    func warm(_ item: AudioItem, guess: Bool = false) {
        // The guess became next
        if !guess, let guessed, guessed.serves(item) {
            guessed.loader.update(with: item)
            Self.replace(&warmed, with: Warmed(item: item, loader: guessed.loader, task: guessed.task))
            self.guessed = nil
            return
        }
        guard item.contentLength > 0, !item.url.isFileURL, warmed?.serves(item) != true, guessed?.serves(item) != true,
              ![heard, producing, next].contains(where: { $0?.item.cacheKey == item.cacheKey }),
              !cache.hasComplete(cacheKey: item.cacheKey, contentLength: item.contentLength),
              let loader = try? StreamLoader(item: item, cache: cache) else { return }
        let warming = Warmed(item: item, loader: loader, task: Task { [self] in await loader.warm(source: source) })
        if guess { Self.replace(&guessed, with: warming) } else { Self.replace(&warmed, with: warming) }
    }

    /// Keeps a dropped next item's download as the warm-up, so reopening it carries on from disk. Replaces a tiny
    /// warm-up when this partial download already holds more bytes, unless it serves `incoming`.
    func keepWarm(_ track: Track, keeping incoming: AudioItem? = nil) {
        let task = track.download
        track.cancel()
        guard let task, !track.loader.isComplete, track.failure == nil, track.item.contentLength > 0, !track.item.url.isFileURL else {
            return
        }
        if let existing = warmed {
            if let incoming, existing.serves(incoming) { return }
            guard existing.loader.available <= StreamLoader.warmLength, track.loader.available > existing.loader.available else {
                return
            }
            Self.replace(&warmed, with: Warmed(item: track.item, loader: track.loader, task: task))
        } else {
            warmed = Warmed(item: track.item, loader: track.loader, task: task)
        }
    }

    func takeWarmed(_ item: AudioItem) -> Warmed? {
        guard let taken = Self.take(item, from: &warmed) ?? Self.take(item, from: &guessed) else { return nil }
        taken.loader.update(with: item)
        return taken
    }

    private static func replace(_ slot: inout Warmed?, with warming: Warmed) {
        slot?.task.cancel()
        slot = warming
    }

    private static func take(_ item: AudioItem, from slot: inout Warmed?) -> Warmed? {
        guard let warming = slot, warming.serves(item) else { return nil }
        slot = nil
        return warming
    }
}
