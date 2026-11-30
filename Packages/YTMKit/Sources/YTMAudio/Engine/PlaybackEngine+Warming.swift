/// googlevideo's first answer for a rarely played song can take over half a second, so the likely next item's start
/// is fetched early into the part file its download carries on from.
extension PlaybackEngine {
    struct Warmed {
        let item: AudioItem
        let loader: StreamLoader
        let task: Task<Void, Never>
        /// A read to the end is under way
        var whole = false

        func serves(_ other: AudioItem) -> Bool {
            item.url == other.url && item.cacheKey == other.cacheKey
        }
    }

    /// Replaces the last of its kind, never a whole read under way, whose part file would go
    func warm(_ item: AudioItem, guess: Bool = false) {
        if !guess, let warmed, warmed.whole, !warmed.task.isCancelled, !warmed.loader.isComplete { return }
        // The guess became next
        if !guess, let guessed, guessed.serves(item) {
            Self.replace(&warmed, with: guessed)
            self.guessed = nil
            return
        }
        guard item.contentLength > 0, !item.url.isFileURL, warmed?.serves(item) != true, guessed?.serves(item) != true,
              ![heard, producing, next].contains(where: { $0?.item.cacheKey == item.cacheKey }),
              cache.completeFile(for: item.cacheKey, length: item.contentLength) == nil,
              let loader = try? StreamLoader(item: item, cache: cache) else { return }
        let warming = Warmed(item: item, loader: loader, task: Task { [self] in await loader.warm(source: source) })
        if guess { Self.replace(&guessed, with: warming) } else { Self.replace(&warmed, with: warming) }
    }

    /// True once whole, a cancel keeps what it read
    func warmWhole(_ item: AudioItem) async -> Bool {
        guard !Task.isCancelled else { return false }
        warm(item)
        guard let warmed, warmed.serves(item), !warmed.loader.isComplete else {
            return cache.completeFile(for: item.cacheKey, length: item.contentLength) != nil
        }
        let (loader, before) = (warmed.loader, warmed.task)
        let task = Task { [self] in
            await before.value
            guard !Task.isCancelled, !loader.isComplete else { return }
            _ = await loader.run(source: source, delivering: false) { _ in }
        }
        self.warmed = Warmed(item: warmed.item, loader: loader, task: task, whole: true)
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        // Done, so a later warm may replace it
        if self.warmed?.task == task { self.warmed?.whole = false }
        return loader.isComplete
    }

    /// Keeps a dropped next item's download as the warm-up, so reopening it carries on from disk. An existing
    /// warm-up, for the item now likely next, wins.
    func keepWarm(_ track: Track) {
        let task = track.download
        track.cancel()
        guard warmed == nil, let task, !track.loader.isComplete, track.failure == nil, track.item.contentLength > 0 else { return }
        warmed = Warmed(item: track.item, loader: track.loader, task: task)
    }

    /// Stops a whole read, so the download carries on from it
    func takeWarmed(_ item: AudioItem) -> Warmed? {
        guard let taken = Self.take(item, from: &warmed) ?? Self.take(item, from: &guessed) else { return nil }
        if taken.whole { taken.task.cancel() }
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
