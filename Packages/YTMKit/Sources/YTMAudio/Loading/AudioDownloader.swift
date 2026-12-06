import Foundation
import Network

/// Keeps songs on the phone for good, outside the play cache and its cap.
public actor AudioDownloader {
    /// Room left on the phone after a download, so it never fills it.
    static let reserveBytes: Int64 = 500 << 20
    static let progressStep = 0.05

    private let directory: URL
    private let playCache: URL
    /// Made on first use, as it clears unfinished parts from the disk.
    private lazy var cache = AudioCache(.init(directory: directory, limit: .max))
    private let source: any ByteSource

    /// `proxies` is asked for at the first download, off the main actor.
    public init(directory: URL, proxies: @escaping @Sendable () -> [ProxyConfiguration]) {
        self.init(directory: directory, playCache: AudioCache.defaultDirectory, proxies: proxies)
    }

    init(directory: URL, playCache: URL, proxies: @escaping @Sendable () -> [ProxyConfiguration]) {
        self.directory = directory
        self.playCache = playCache
        source = HTTPByteSource(proxies: proxies)
    }

    public nonisolated func file(for key: String) -> URL {
        directory.appending(path: AudioCache.safeName(key))
    }

    /// Only a file in its own folder
    public nonisolated func holds(_ url: URL) -> Bool {
        url.isFileURL && url == file(for: url.lastPathComponent)
    }

    /// Keys of the songs whole in the play cache that replay offline
    public func playCacheKeys() -> [String] {
        AudioCache.recordedKeys(in: playCache)
    }

    /// Throws `CancellationError` when cancelled and `AudioFailure` otherwise.
    public func download(_ item: AudioItem, progress: @Sendable (Double) -> Void) async throws {
        if cache.completeFile(for: item.cacheKey, length: item.contentLength) != nil { return }
        // A song played lately may already be whole in the play cache
        let played = playCache.appending(path: AudioCache.safeName(item.cacheKey))
        if !(AudioCache.isWhole(played, length: item.contentLength) && cache.adopt(played, as: item.cacheKey)) {
            try await fetch(item, progress: progress)
        }
        // The download plays in place of the song in any format, so those would only take room under the cap
        guard let dash = item.cacheKey.lastIndex(of: "-") else { return }
        for copy in AudioCache.cachedFiles(in: playCache, prefix: String(item.cacheKey[...dash])) {
            try? FileManager.default.removeItem(at: copy)
        }
    }

    private func fetch(_ item: AudioItem, progress: @Sendable (Double) -> Void) async throws {
        try checkRoom(for: item.contentLength)
        let loader = try StreamLoader(item: item, cache: cache)
        var reported = 0.0
        let failure = await loader.run(source: source) { _ in
            guard loader.total > 0 else { return }
            let fraction = Double(loader.available) / Double(loader.total)
            if fraction - reported >= Self.progressStep {
                reported = fraction
                progress(fraction)
            }
        }
        if let failure { throw failure }
        guard loader.isComplete else { throw CancellationError() }
    }

    /// Copies a file on the phone in by path, over any held under `key` only once whole
    public func keep(_ file: URL, as key: String) throws(AudioFailure) {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        // Made first, as the room is the folder's volume's
        let cache = cache
        try checkRoom(for: Int64(size))
        guard cache.adopt(file, as: key) else { throw .damaged }
    }

    public func remove(_ keys: [String]) {
        for key in keys { cache.remove(key) }
    }

    /// Clears files left by downloads the app no longer knows of.
    public func removeAll(except keys: Set<String>) {
        cache.removeAll(except: keys)
    }

    private func checkRoom(for length: Int64) throws(AudioFailure) {
        let free = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        if let free, free < max(length, 0) + Self.reserveBytes { throw .storage }
    }
}
