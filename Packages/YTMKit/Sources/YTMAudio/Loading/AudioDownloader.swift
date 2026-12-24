import Foundation

/// Keeps songs on the phone for good, outside the play cache and its cap.
public actor AudioDownloader {
    /// Room left on the phone after a download, so it never fills it.
    static let reserveBytes: Int64 = 500 << 20
    static let progressStep = 0.05
    /// As many as `Downloads` runs at once, each holding a file on disk and two handles
    static let maxParts = 2

    package nonisolated let directory: URL
    private let playCache: URL
    /// Made on first use, as it clears unfinished parts from the disk.
    private lazy var cache = AudioCache(.init(directory: directory, limit: .max))
    let source: any ByteSource
    /// The folder's volume's room, nil if it can't be read
    private let freeBytes: @Sendable (URL) -> Int64?
    /// Downloads the network cut short, oldest first and one a song, for the next try to carry on from
    private var parts: [StreamLoader] = []

    /// `proxy` sets up the session at the first download, off the main actor.
    public init(directory: URL, proxy: @escaping @Sendable (URLSessionConfiguration) -> Void) {
        self.init(directory: directory, playCache: AudioCache.defaultDirectory, source: HTTPByteSource(proxy: proxy))
    }

    /// Shares the player's session so playback and downloads reuse googlevideo connections
    package init(directory: URL, playCache: URL = AudioCache.defaultDirectory, sharing player: AudioPlayer) {
        self.init(directory: directory, playCache: playCache, source: player.source)
    }

    init(directory: URL, playCache: URL, proxy: @escaping @Sendable (URLSessionConfiguration) -> Void) {
        self.init(directory: directory, playCache: playCache, source: HTTPByteSource(proxy: proxy))
    }

    init(
        directory: URL, playCache: URL = AudioCache.defaultDirectory, source: any ByteSource,
        freeBytes: @escaping @Sendable (URL) -> Int64? = { AudioDownloader.freeBytes(in: $0) }
    ) {
        self.directory = directory
        self.playCache = playCache
        self.source = source
        self.freeBytes = freeBytes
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

    /// Adopts a whole copy from the play cache with no network request, dropping duplicate cached formats
    package func adoptPlayCache(cacheKey: String, contentLength: Int64? = nil) -> Bool {
        if cache.hasComplete(cacheKey: cacheKey, contentLength: contentLength) {
            removePlayCacheCopies(of: cacheKey)
            return true
        }
        let played = playCache.appending(path: AudioCache.safeName(cacheKey))
        guard AudioCache.isWhole(played, length: contentLength ?? 0), cache.adopt(played, as: cacheKey) else {
            return false
        }
        removePlayCacheCopies(of: cacheKey)
        return true
    }

    /// Throws `CancellationError` when cancelled and `AudioFailure` otherwise.
    public func download(_ item: AudioItem, progress: @Sendable (Double) -> Void) async throws {
        if cache.hasComplete(cacheKey: item.cacheKey, contentLength: item.contentLength) { return }
        // A song played lately may already be whole in the play cache
        if !adoptPlayCache(cacheKey: item.cacheKey, contentLength: item.contentLength) {
            do {
                try await fetch(item, progress: progress)
            } catch AudioFailure.storage {
                // The parts would only keep the phone full
                parts.removeAll()
                throw AudioFailure.storage
            }
            removePlayCacheCopies(of: item.cacheKey)
        }
    }

    /// The download plays in place of the song in any format, so play-cache copies only take room under the cap
    private func removePlayCacheCopies(of cacheKey: String) {
        guard let dash = cacheKey.lastIndex(of: "-") else { return }
        for copy in AudioCache.cachedFiles(in: playCache, prefix: String(cacheKey[...dash])) {
            try? FileManager.default.removeItem(at: copy)
        }
    }

    private func fetch(_ item: AudioItem, progress: @Sendable (Double) -> Void) async throws {
        let part = takePart(for: item)
        let missing = item.contentLength - (part?.available ?? 0)
        do {
            try checkRoom(for: missing)
        } catch {
            // Other songs' parts may be all that's in the way
            parts.removeAll()
            try checkRoom(for: missing)
        }
        // A fresh fetch, as SABR's old session may have lapsed since
        part?.update(with: item, keepingFetch: false)
        let loader = try part ?? StreamLoader(item: item, cache: cache)
        func fraction() -> Double { loader.total > 0 ? Double(loader.available) / Double(loader.total) : 0 }
        var reported = fraction()
        if reported > 0 { progress(reported) }
        let failure = await loader.run(source: source, saving: true) { _ in
            let now = fraction()
            if now - reported >= Self.progressStep {
                reported = now
                progress(now)
            }
        }
        if !loader.isComplete, failure == nil || failure == .dropped, fraction() > 0 {
            parts.removeAll { $0.item.id == item.id }
            parts.append(loader)
            if parts.count > Self.maxParts { parts.removeFirst() }
        }
        if let failure { throw failure }
        guard loader.isComplete else { throw CancellationError() }
    }

    /// The song's part, let go should it be of another file
    private func takePart(for item: AudioItem) -> StreamLoader? {
        guard let index = parts.firstIndex(where: { $0.item.id == item.id }) else { return nil }
        let part = parts.remove(at: index)
        return item.continues(part.item) ? part : nil
    }

    /// The items' IDs of the parts held
    package var partIDs: [String] { parts.map(\.item.id) }

    package func dropParts(of ids: [String]) {
        parts.removeAll { ids.contains($0.item.id) }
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
        guard length <= .max - Self.reserveBytes else { throw .storage }
        if let free = freeBytes(directory), free < max(length, 0) + Self.reserveBytes { throw .storage }
    }

    static func freeBytes(in directory: URL) -> Int64? {
        var directory = directory
        // A URL keeps what it last read, from before any parts went
        directory.removeAllCachedResourceValues()
        return try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }
}

extension URL {
    /// The folder's own files in one listing, empty when it fails, so a missing name says nothing until its file is checked
    package func fileNames() -> Set<String> {
        var names = Set<String>()
        AudioCache.visitFiles(in: self) { name, _ in names.insert(name) }
        return names
    }
}
