import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import os
import Synchronization
import UniformTypeIdentifiers

/// Artwork decoded off the main actor at the size shown, from memory, then the downloads' artwork, then
/// `HTTP.media`'s disk URL cache, then the network.
public final class ImagePipeline: Sendable {
    public static let shared = ImagePipeline()

    /// Now Playing (the phone's width less its margins, at 3x), album headers, lock screen and widget artwork
    public static let playerEdge = 1080
    /// Cards, grids and speed dial tiles
    public static let cardEdge = 384
    /// Rows, mini player and small badges
    public static let smallEdge = 128
    static let canonicalTiers = [smallEdge, cardEdge, playerEdge]

    /// In bytes, enough for a Home feed's cards and the player's 1080-pixel copy to outlast a scroll
    static let memoryLimit = 96 << 20
    /// In the background nothing draws, so room for the playing song's player and row copies and the next song's,
    /// which Now Playing decodes for the lock screen
    static let hiddenLimit = 10 << 20
    /// Prefetches at once per page, matching the media session's per-host limit
    private static let prefetchWidth = 8
    private static let log = Logger(subsystem: "Lily", category: "ImagePipeline")
    /// Downloaded songs' artwork, at the player's size, which serves every smaller one.
    private static let kept = artwork(in: FileStore.shared.downloads)
    /// Past this a picture isn't decoded, as one declaring a huge size would need hundreds of MB
    static let maxPixels = 40_000_000
    // Stop oversized transfers before ImageIO gets a look at the pixel count
    static let maxTransferBytes = 16 << 20
    private static let jpegEOI = Data([0xff, 0xd9])

    typealias DataLoader = @Sendable (URLRequest, StaleCopy?, ArtworkPriority, URLCache) async throws -> Data

    private struct KeptIndex {
        var folders: [String: Set<String>] = [:]
        /// Monotonic across every folder mutation and capacity eviction so a stale scan can never suffer an ABA match
        var generation: UInt64 = 0
    }

    let memory: MemoryCache
    private let cache: URLCache
    private let keptFolder: URL
    private let keptFolderKey: String
    let transfers: ArtworkTransfers
    private let downloads = Joined<String, CGImage?>()
    private let keeping = Joined<String, Void>()
    private let tierKeys = Mutex([String: [String]]())
    /// Lazily populated filename index per offline artwork folder so cache misses skip disk checks
    private let keptIndex = Mutex(KeptIndex())

    init(
        memoryLimit: Int = ImagePipeline.memoryLimit,
        cache: URLCache = HTTP.artworkCache,
        keptFolder: URL = ImagePipeline.kept,
        loader: @escaping DataLoader = ImagePipeline.mediaData
    ) {
        self.memory = MemoryCache(limit: memoryLimit)
        self.cache = cache
        self.keptFolder = keptFolder
        self.keptFolderKey = Self.folderKey(keptFolder)
        self.transfers = ArtworkTransfers(loader: loader, cache: cache)
    }

    /// The disk cache's size, apart from downloaded songs' artwork
    @concurrent
    package func diskCacheBytes() async -> Int64 {
        Int64(cache.currentDiskUsage)
    }

    /// Downloaded songs' artwork stays, as does what's decoded in memory
    @concurrent
    package func clearDiskCache() async {
        cache.removeAllCachedResponses()
        transfers.clearMisses()
    }

    /// Snaps square requests into three shared tiers so rows, cards, headers and Now Playing share cached bytes
    public static func canonicalEdge(for pixelEdge: Int) -> Int {
        canonicalTiers[tierIndex(for: pixelEdge)]
    }

    private static func tierIndex(for pixelEdge: Int) -> Int {
        if pixelEdge <= 168 { return 0 }
        if pixelEdge <= 480 { return 1 }
        return 2
    }

    /// Normalises protocol-relative URLs and strips the FIFE size suffix so size variants share one key
    public static func canonicalKey(_ url: String) -> String {
        Thumbnail.canonicalKey(url)
    }

    /// Rounds a banner dimension up to a 64 px step so 1-2 pt safe-area jitter hits cache
    public static func quantised(_ pixels: Int, cap: Int = 2048) -> Int {
        let clamped = min(max(pixels, 64), cap)
        return ((clamped + 63) / 64) * 64
    }

    /// Scaled so its shorter side is `pixelEdge` pixels, and cut to `maxWidth` about its middle where wider (a
    /// banner filling a frame narrower than the photograph); nil when it can't be had or the caller was cancelled.
    public func image(for url: String, pixelEdge: Int, maxWidth: Int? = nil) async -> CGImage? {
        await image(for: url, pixelEdge: pixelEdge, maxWidth: maxWidth, priority: .onDemand)
    }

    // Now Playing needs the next cover decoded as well as downloaded
    package func prefetchPlayerArtwork(_ url: String) async {
        _ = await image(for: url, pixelEdge: Self.playerEdge, maxWidth: nil, priority: .prefetch)
    }

    private struct PrefetchMiss: Error {}

    private func image(for url: String, pixelEdge: Int, maxWidth: Int?, priority: ArtworkPriority) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let (edge, cut) = Self.resolve(pixelEdge, maxWidth: maxWidth)
        let key = memoryKey(for: url, pixelEdge: edge, maxWidth: cut)
        if let image = memory[key] { return image }
        return await load(key, priority: priority, on: downloads) { [self] in
            if let image = memory[key] { return image }
            let image = await fetch(ResolvedURL(url), edge: edge, maxWidth: cut, priority: priority)
            if let image { memory.insert(image, for: key) }
            return image
        }
    }

    private func load(
        _ key: String, priority: ArtworkPriority, on downloads: isolated Joined<String, CGImage?>,
        fetch: @escaping @Sendable () async -> CGImage?
    ) async -> CGImage? {
        if priority !== ArtworkPriority.onDemand {
            guard !downloads.isRunning(key) else { return nil }
            return try? await downloads.value(for: key, priority: priority.joined()) {
                guard let image = await fetch() else { throw PrefetchMiss() }
                return image
            }
        }
        do {
            return try await downloads.value(for: key, fetch)
        } catch is PrefetchMiss {
            // Playback can still use mobile data if the prefetch lost Wi-Fi
            return try? await downloads.value(for: key, fetch)
        } catch {
            return nil
        }
    }

    /// Empties memory but for playing's player and row copies, shown on return, held to hiddenLimit in the background
    /// Artwork on screen stays as its views hold it, so only what Back or a scroll reuses is read from disk again
    public func setHidden(_ hidden: Bool, keeping playing: String? = nil) {
        if hidden { tierKeys.withLock { $0.removeAll() } }
        memory.setLimit(hidden ? Self.hiddenLimit : Self.memoryLimit, keeping: Self.playingKeys(playing))
    }

    /// As `setHidden` empties it, leaving the limit, for a memory warning, which may come in either state.
    public func purge(keeping playing: String? = nil) {
        tierKeys.withLock { $0.removeAll() }
        memory.removeAll(keeping: Self.playingKeys(playing))
    }

    private static func playingKeys(_ playing: String?) -> [String] {
        playing.map { url in [playerEdge, smallEdge].map { key(url, $0) } } ?? []
    }

    /// Without fetching or touching disk
    public func cachedImage(for url: String, pixelEdge: Int, maxWidth: Int? = nil) -> CGImage? {
        memory[memoryKey(for: url, pixelEdge: pixelEdge, maxWidth: maxWidth)]
    }

    private func memoryKey(for url: String, pixelEdge: Int, maxWidth: Int?) -> String {
        if let maxWidth, maxWidth > 0 { return Self.key(url, pixelEdge, maxWidth: maxWidth) }
        return keys(for: url)[Self.tierIndex(for: pixelEdge)]
    }

    /// A row checks its placeholder and exact tier on the main actor, share the URL parsing across both
    private func keys(for url: String) -> [String] {
        if let keys = tierKeys.withLock({ $0[url] }) { return keys }
        let resolved = ResolvedURL(url)
        let keys = Self.canonicalTiers.map { resolved.key(edge: $0) }
        if url.utf8.count <= 1024 {
            tierKeys.withLock { cache in
                if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
                cache[url] = keys
            }
        }
        return keys
    }

    /// Memory only: `pixelEdge`'s tier, else the nearest larger one, else (with `orSmaller`) the largest smaller one
    public func cachedImage(for url: String, atLeast pixelEdge: Int, orSmaller: Bool) -> CGImage? {
        memoryImage(keys(for: url), atLeast: Self.tierIndex(for: pixelEdge), orSmaller: orSmaller)
    }

    private func memoryImage(_ keys: [String], atLeast tier: Int, orSmaller: Bool) -> CGImage? {
        for key in keys[tier...] {
            if let image = memory[key] { return image }
        }
        guard orSmaller else { return nil }
        for key in keys[..<tier].reversed() {
            if let image = memory[key] { return image }
        }
        return nil
    }

    /// Decodes from memory, offline artwork or disk cache at `pixelEdge` or any larger tier without touching the wire
    @concurrent
    public func cachedOnDisk(for url: String, pixelEdge: Int, allowStale: Bool = false) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let edge = Self.canonicalEdge(for: pixelEdge)
        let key = memoryKey(for: url, pixelEdge: edge, maxWidth: nil)
        if let image = memory[key] { return image }
        let image: CGImage? = switch localVariant(ResolvedURL(url), edge: edge) {
        case .image(let local): local
        case .miss(_, _, let stale, _):
            allowStale && !Task.isCancelled ? stale.flatMap { Self.decode($0.data, edge: edge) } : nil
        }
        guard let image else { return nil }
        memory.insert(image, for: key)
        return image
    }

    /// Into the disk URL cache without decoding, so memory stays bounded, nothing more starts once cancelled
    public func prefetch(_ urls: [String], pixelEdge: Int, width: Int = 8) async {
        let edge = Self.canonicalEdge(for: pixelEdge)
        let limit = max(1, min(width, Self.prefetchWidth))
        var seen = Set<String>()
        var wanted: [(resolved: ResolvedURL, key: String)] = []
        wanted.reserveCapacity(urls.count)
        for url in urls {
            if Task.isCancelled { return }
            // A long prefetch must leave the visible rows' tier keys in place
            let resolved = ResolvedURL(url)
            let key = resolved.key(edge: edge)
            guard seen.insert(key).inserted, memory[key] == nil else { continue }
            wanted.append((resolved, key))
        }
        await wanted.concurrently(limit) { [self] art -> Void in
            guard !Task.isCancelled, await self.shouldPrefetch(art, edge: edge, on: self.downloads) else { return }
            await self.download(art.resolved, edge: edge)
        } take: { _ in true }
    }

    // A bigger cover may have started or finished while this row waited for a slot
    private func shouldPrefetch(
        _ art: (resolved: ResolvedURL, key: String), edge: Int, on downloads: isolated Joined<String, CGImage?>
    ) -> Bool {
        func available(_ key: String) -> Bool {
            memory[key] != nil || downloads.isRunning(key)
        }
        return !available(art.key) && !Self.largerTiers(than: edge).contains { available(art.resolved.key(edge: $0)) }
    }

    /// Keeps `url`'s artwork in the `downloads` folder until `keepOnly` lets it go, so it shows offline
    @concurrent
    package func keep(_ url: String, in downloads: URL) async {
        let folder = Self.artwork(in: downloads)
        let file = Self.hashedFile(Thumbnail.canonicalKey(url), in: folder)
        let key = file.path(percentEncoded: false)
        _ = try? await keeping.value(for: key) { [self, cache, transfers] in
            guard !self.hasKept(url, in: downloads) else { return }
            if let requestURL = Self.requestURL(url, edge: Self.playerEdge) {
                let baseRequest = Self.request(for: requestURL)
                let lookup = Self.cacheLookup(for: baseRequest, in: cache)
                let data: Data
                if case .fresh(let cached) = lookup, Self.source(cached) != nil {
                    data = cached
                } else {
                    var request = baseRequest
                    if case .fresh = lookup {
                        cache.removeCachedResponse(for: baseRequest)
                        request.cachePolicy = .reloadIgnoringLocalCacheData
                    }
                    do {
                        data = try await transfers.data(for: request, stale: lookup.stale, use: .save).data
                        // A broken picture would otherwise count as saved forever
                        guard Self.source(data) != nil else {
                            cache.removeCachedResponse(for: baseRequest)
                            return
                        }
                    } catch {
                        // A lost connection or a refusal that may pass leaves it for another time
                        guard let status = (error as? YTMError)?.status, [404, 410].contains(status) else { return }
                        data = Data()
                    }
                }
                // Release the duplicate only once the offline copy is safely on disk
                if file.save(data, log: Self.log) {
                    self.updateKeptIndex(in: folder, adding: [file.lastPathComponent])
                    if !data.isEmpty { cache.removeCachedResponse(for: baseRequest) }
                }
            } else if file.save(Data(), log: Self.log) {
                self.updateKeptIndex(in: folder, adding: [file.lastPathComponent])
            }
        }
    }

    /// True when offline artwork for `url` is already saved in `downloads`
    package func hasKept(_ url: String, in downloads: URL) -> Bool {
        keptName(for: ResolvedURL(url), in: Self.artwork(in: downloads)) != nil
    }

    /// Decodes embedded audio tag artwork with the pixel-bomb guard and saves it in `downloads`'s artwork folder
    @discardableResult
    package func keepEmbedded(_ data: Data, for url: String, in downloads: URL) -> CGImage? {
        let folder = Self.artwork(in: downloads)
        guard let image = Self.decode(data, edge: Self.playerEdge),
              let jpeg = Self.jpeg(image)
        else { return nil }
        let file = Self.hashedFile(Thumbnail.canonicalKey(url), in: folder)
        guard file.save(jpeg, log: Self.log) else { return nil }
        updateKeptIndex(in: folder, adding: [file.lastPathComponent])
        return image
    }

    /// For keeping on disk, or cut to its middle square and scaled while encoding to at most square pixels a side
    public static func jpeg(_ image: CGImage, square: Int? = nil, quality: Double = 0.85) -> Data? {
        let side = min(image.width, image.height)
        let middle = CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)
        let data = NSMutableData()
        guard let cut = square == nil ? image : image.cropping(to: middle),
              let jpeg = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        // ImageIO scales a smaller picture up to the size given
        options[kCGImageDestinationImageMaxPixelSize] = square.map { min($0, side) }
        CGImageDestinationAddImage(jpeg, cut, options as CFDictionary)
        return CGImageDestinationFinalize(jpeg) ? data as Data : nil
    }

    @concurrent
    package func keepOnly(_ urls: Set<String>, in downloads: URL) async {
        let folder = Self.artwork(in: downloads)
        let files = FileManager.default
        let generation = keptIndex.withLock(\.generation)
        guard let entries = try? files.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) else {
            return
        }
        if entries.isEmpty {
            clearKeptIndex(in: folder, ifUnchangedSince: generation)
            return
        }
        var onDisk = Set(entries)
        var kept = Set<String>()
        var added: [String] = []
        var removed: [String] = []
        for url in urls {
            let canonicalKey = Thumbnail.canonicalKey(url)
            let canonicalName = Self.hashedName(canonicalKey)
            if canonicalKey != url, !onDisk.contains(canonicalName) {
                let legacyName = Self.hashedName(url)
                if onDisk.contains(legacyName) {
                    let legacy = folder.appending(path: legacyName)
                    let canonical = folder.appending(path: canonicalName)
                    if (try? files.moveItem(at: legacy, to: canonical)) != nil {
                        onDisk.remove(legacyName)
                        onDisk.insert(canonicalName)
                        removed.append(legacyName)
                        added.append(canonicalName)
                    } else {
                        kept.insert(legacyName)
                    }
                }
            }
            kept.insert(canonicalName)
        }
        for name in onDisk where !kept.contains(name) {
            if (try? files.removeItem(at: folder.appending(path: name))) != nil {
                removed.append(name)
            }
        }
        if !added.isEmpty || !removed.isEmpty {
            updateKeptIndex(in: folder, adding: added, removing: removed)
        }
    }

    private static func resolve(_ pixelEdge: Int, maxWidth: Int?) -> (edge: Int, maxWidth: Int?) {
        if let maxWidth, maxWidth > 0 { return (pixelEdge, maxWidth) }
        return (canonicalEdge(for: pixelEdge), nil)
    }

    private static func largerTiers(than edge: Int) -> ArraySlice<Int> {
        canonicalTiers.drop { $0 <= edge }
    }

    private struct ResolvedURL: Sendable {
        let raw: String
        let normalised: String
        let fife: String.Index?
        let isWide: Bool

        init(_ url: String) {
            raw = url
            let normalised = Thumbnail.normalised(url)
            self.normalised = normalised
            let eq = Thumbnail.fifeIndex(in: normalised)
            fife = eq
            isWide = eq.map { Thumbnail.isWide(normalised: normalised, eq: $0) } ?? false
        }

        var canonicalKey: String {
            fife.map { String(normalised[..<$0]) } ?? normalised
        }

        func requested(edge: Int, maxWidth: Int? = nil) -> String {
            guard let eq = fife else { return normalised }
            if let maxWidth, maxWidth > 0 {
                return Thumbnail.cropped(
                    normalised: normalised, eq: eq, width: ImagePipeline.quantised(maxWidth), height: ImagePipeline.quantised(edge)
                )
            }
            if isWide {
                return "\(normalised[..<eq])=h\(edge)-l\(Thumbnail.quality)-rj"
            }
            let resized = Thumbnail.resized(normalised: normalised, eq: eq, edge: edge)
            // WebP cuts ~25% off row and card tiers, while 1080 px and banners stay smaller as JPEG
            let base = normalised[..<eq]
            if edge <= ImagePipeline.cardEdge, resized.hasSuffix("-rj"),
               resized.utf8.starts(with: base.utf8),
               resized.utf8.dropFirst(base.utf8.count).starts(with: "=w\(edge)-h\(edge)-".utf8) {
                return "\(resized.dropLast(2))rw"
            }
            return resized
        }

        func requestURL(edge: Int, maxWidth: Int? = nil) -> URL? {
            URL(string: requested(edge: edge, maxWidth: maxWidth)).flatMap { HTTP.isAllowed($0) ? $0 : nil }
        }

        func key(edge: Int, maxWidth: Int? = nil) -> String {
            if let maxWidth, maxWidth > 0 {
                let h = ImagePipeline.quantised(edge), w = ImagePipeline.quantised(maxWidth)
                return "\(h):\(requested(edge: edge, maxWidth: maxWidth)):w\(w)"
            }
            return "\(edge):\(requested(edge: edge))"
        }
    }

    private static func artwork(in downloads: URL) -> URL {
        downloads.appending(path: "Artwork", directoryHint: .isDirectory)
    }

    /// Canonical filename first, falling back to the legacy raw-URL hash so existing offline downloads stay readable
    static func keptFile(_ url: String, in folder: URL = kept) -> URL {
        let canonicalKey = Thumbnail.canonicalKey(url)
        let canonical = hashedFile(canonicalKey, in: folder)
        if FileManager.default.fileExists(atPath: canonical.path(percentEncoded: false)) {
            return canonical
        }
        if canonicalKey != url {
            let legacy = hashedFile(url, in: folder)
            if FileManager.default.fileExists(atPath: legacy.path(percentEncoded: false)) {
                return legacy
            }
        }
        return canonical
    }

    private static func folderKey(_ folder: URL) -> String {
        let path = folder.standardizedFileURL.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private func folderKey(for folder: URL) -> String {
        folder == keptFolder ? keptFolderKey : Self.folderKey(folder)
    }

    /// Lazily indexes a folder's filenames so cache misses and prefetches avoid repeated disk probes
    func keptNames(
        in folder: URL,
        scan: (String) -> Set<String> = { Set((try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? []) }
    ) -> Set<String> {
        let key = folderKey(for: folder)
        while true {
            let snapshot: (names: Set<String>?, generation: UInt64) = keptIndex.withLock { index in
                (index.folders[key], index.generation)
            }
            if let names = snapshot.names { return names }
            let loaded = scan(key)
            let settled: Set<String>? = keptIndex.withLock { index in
                if let existing = index.folders[key] { return existing }
                guard index.generation == snapshot.generation else { return nil }
                ensureKeptIndexCapacity(in: &index, for: key)
                index.folders[key] = loaded
                return loaded
            }
            if let settled { return settled }
        }
    }

    private func ensureKeptIndexCapacity(in index: inout KeptIndex, for key: String) {
        guard index.folders[key] == nil, index.folders.count >= 8 else { return }
        let primary = index.folders[keptFolderKey]
        index.folders.removeAll(keepingCapacity: true)
        if let primary { index.folders[keptFolderKey] = primary }
        index.generation &+= 1
    }

    private func clearKeptIndex(in folder: URL, ifUnchangedSince generation: UInt64) {
        let key = folderKey(for: folder)
        keptIndex.withLock { index in
            if index.generation == generation {
                ensureKeptIndexCapacity(in: &index, for: key)
                index.generation &+= 1
                index.folders[key] = []
            } else {
                // A concurrent keep or keepEmbedded landed during the empty directory read, so force a fresh scan
                index.generation &+= 1
                index.folders[key] = nil
            }
        }
    }

    private func updateKeptIndex(in folder: URL, adding: [String] = [], removing: [String] = []) {
        let key = folderKey(for: folder)
        keptIndex.withLock { index in
            index.generation &+= 1
            // Only touch an existing index so an unscanned folder still finds earlier launches' files
            guard index.folders[key] != nil else { return }
            // Mutating in place, copying the set out first would duplicate every name on each save
            for name in removing { index.folders[key]?.remove(name) }
            for name in adding { index.folders[key]?.insert(name) }
        }
    }

    private func keptName(for resolved: ResolvedURL, in folder: URL) -> String? {
        let names = keptNames(in: folder)
        guard !names.isEmpty else { return nil }
        let canonical = Self.hashedName(resolved.canonicalKey)
        if names.contains(canonical) { return canonical }
        if resolved.canonicalKey != resolved.raw {
            let legacy = Self.hashedName(resolved.raw)
            if names.contains(legacy) { return legacy }
        }
        return nil
    }

    /// Reads offline artwork when indexed, ignoring empty tombstones
    private func readKept(_ resolved: ResolvedURL, in folder: URL) -> Data? {
        guard let name = keptName(for: resolved, in: folder) else { return nil }
        guard let data = try? Data(contentsOf: folder.appending(path: name)) else {
            updateKeptIndex(in: folder, removing: [name])
            return nil
        }
        return data.isEmpty ? nil : data
    }

    private static func hashedName(_ key: String) -> String {
        var copy = key
        var hasher = SHA256()
        copy.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        return hasher.finalize().hex
    }

    private static func hashedFile(_ key: String, in folder: URL) -> URL {
        folder.appending(path: hashedName(key))
    }

    /// By what is requested, so artwork stored at different sizes shares one decode and download, a cut one quantised
    static func key(_ url: String, _ edge: Int, maxWidth: Int? = nil) -> String {
        ResolvedURL(url).key(edge: edge, maxWidth: maxWidth)
    }

    private enum LocalVariant {
        case image(CGImage)
        case miss(requestURL: URL?, lookup: CacheLookup, fallbackStale: StaleCopy?, failedFreshDecode: Bool)
    }

    /// Reuses a larger memory decode, offline cover, or fresh disk tier locally before going over the wire
    private func localVariant(_ resolved: ResolvedURL, edge: Int) -> LocalVariant {
        for tier in Self.largerTiers(than: edge) {
            if let larger = memory[resolved.key(edge: tier)] {
                return .image(Self.scaleDown(larger, edge: edge) ?? larger)
            }
        }
        if let data = readKept(resolved, in: keptFolder),
           let image = Self.decode(data, edge: edge) {
            return .image(image)
        }
        guard let exactURL = resolved.requestURL(edge: edge) else {
            return .miss(requestURL: nil, lookup: .miss, fallbackStale: nil, failedFreshDecode: false)
        }
        let exactRequest = URLRequest(url: exactURL)
        let exactLookup = Self.cacheLookup(for: exactRequest, in: cache)
        var failedFreshDecode = false
        if case .fresh(let data) = exactLookup {
            if let image = Self.decode(data, edge: edge) { return .image(image) }
            cache.removeCachedResponse(for: exactRequest)
            failedFreshDecode = true
        }
        var fallbackStale = exactLookup.stale
        if resolved.fife != nil {
            for tier in Self.largerTiers(than: edge) {
                guard let tierURL = resolved.requestURL(edge: tier), tierURL != exactURL else { continue }
                let tierRequest = URLRequest(url: tierURL)
                let tierLookup = Self.cacheLookup(for: tierRequest, in: cache)
                if case .fresh(let data) = tierLookup {
                    if let image = Self.decode(data, edge: edge) { return .image(image) }
                    cache.removeCachedResponse(for: tierRequest)
                } else if fallbackStale == nil, case .stale(let copy) = tierLookup {
                    fallbackStale = copy
                }
            }
        }
        return .miss(requestURL: exactURL, lookup: exactLookup, fallbackStale: fallbackStale, failedFreshDecode: failedFreshDecode)
    }

    @concurrent
    private func fetch(_ resolved: ResolvedURL, edge: Int, maxWidth: Int?, priority: ArtworkPriority) async -> CGImage? {
        let decodeEdge = maxWidth.map { _ in Self.quantised(edge) } ?? edge
        let decodeMaxWidth = maxWidth.map { Self.quantised($0) }
        let requestURL: URL
        let lookup: CacheLookup
        let fallbackStale: StaleCopy?
        var failedFreshDecode = false
        if maxWidth == nil {
            switch localVariant(resolved, edge: edge) {
            case .image(let image):
                return image
            case .miss(let exactURL, let exactLookup, let stale, let exactFailed):
                guard let exactURL else {
                    Self.log.debug("Skipped artwork from a host the app doesn't use.")
                    return nil
                }
                requestURL = exactURL
                lookup = exactLookup
                fallbackStale = stale
                failedFreshDecode = exactFailed
            }
        } else {
            if let data = readKept(resolved, in: keptFolder),
               let image = Self.decode(data, edge: decodeEdge, maxWidth: decodeMaxWidth) {
                return image
            }
            guard let bannerURL = resolved.requestURL(edge: edge, maxWidth: maxWidth) else {
                Self.log.debug("Skipped artwork from a host the app doesn't use.")
                return nil
            }
            requestURL = bannerURL
            let cacheRequest = URLRequest(url: requestURL)
            lookup = Self.cacheLookup(for: cacheRequest, in: cache)
            fallbackStale = lookup.stale
            if case .fresh(let cached) = lookup {
                if let image = Self.decode(cached, edge: decodeEdge, maxWidth: decodeMaxWidth) {
                    return image
                }
                cache.removeCachedResponse(for: cacheRequest)
                failedFreshDecode = true
            }
        }
        let prefetch = priority !== ArtworkPriority.onDemand
        var baseRequest = Self.request(for: requestURL, prefetch: prefetch)
        if failedFreshDecode {
            // Bypass URLCache so corrupt cached bytes recover over the network on the first load
            baseRequest.cachePolicy = .reloadIgnoringLocalCacheData
        }
        let larger: [URL] = if maxWidth == nil, resolved.fife != nil {
            Self.largerTiers(than: edge).compactMap { tier in
                resolved.requestURL(edge: tier).flatMap { $0 == requestURL ? nil : $0 }
            }
        } else {
            []
        }
        // Only artwork that decodes is kept, so a bad body is dropped from URLCache straight away
        func decoded(_ result: ArtworkTransfers.Result) throws -> CGImage? {
            try Task.checkCancellation()
            if let image = Self.decode(result.data, edge: decodeEdge, maxWidth: decodeMaxWidth) { return image }
            Self.log.debug("Undecodable artwork.")
            cache.removeCachedResponse(for: URLRequest(url: result.url))
            return nil
        }
        do {
            let use: ArtworkTransfers.Use = prefetch ? .prefetch(larger: larger, priority: priority) : .display(larger: larger)
            let result = try await transfers.data(for: baseRequest, stale: lookup.stale, use: use)
            if let image = try decoded(result) { return image }
            guard !prefetch, result.url != requestURL else { return nil }
            // Joined a corrupt larger tier, fall back to fetching the exact tier requested
            let exact = try await transfers.data(for: baseRequest, stale: lookup.stale, use: .display())
            return try decoded(exact)
        } catch {
            // Offline or timed out, an expired copy on disk beats a placeholder
            guard !prefetch, !Task.isCancelled, let stale = fallbackStale else { return nil }
            return Self.decode(stale.data, edge: decodeEdge, maxWidth: decodeMaxWidth)
        }
    }

    /// A larger copy will do, even if it's still on its way
    @concurrent
    private func download(_ resolved: ResolvedURL, edge: Int) async {
        if keptName(for: resolved, in: keptFolder) != nil { return }
        guard let requestURL = resolved.requestURL(edge: edge) else { return }
        let request = Self.request(for: requestURL, prefetch: true)
        let lookup = Self.cacheLookup(for: request, in: cache)
        if case .fresh = lookup { return }
        var larger: [URL] = []
        if resolved.fife != nil {
            for tier in Self.largerTiers(than: edge) {
                guard let url = resolved.requestURL(edge: tier), url != requestURL else { continue }
                if case .fresh = Self.cacheLookup(for: URLRequest(url: url), in: cache) { return }
                larger.append(url)
            }
        }
        _ = try? await transfers.data(for: request, stale: lookup.stale, use: .prefetch(larger: larger))
    }

    // Google's image CDNs all speak QUIC, so skip the TCP handshake on the first fetch
    private static let http3Domains = ["ytimg.com", "googleusercontent.com", "ggpht.com", "gstatic.com"]

    static func request(for url: URL, prefetch: Bool = false) -> URLRequest {
        var request = URLRequest(url: url)
        if let host = url.host(), http3Domains.contains(where: { HostAllowlist.isHost(host, within: $0) }) {
            request.assumesHTTP3Capable = true
        }
        if prefetch {
            request.allowsConstrainedNetworkAccess = false
            request.allowsExpensiveNetworkAccess = false
            // A visible row picking this up shouldn't wait twenty seconds for a stalled download
            request.timeoutInterval = 3
        }
        return request
    }

    static func revalidationRequest(for request: URLRequest, stale: StaleCopy?) -> URLRequest {
        var wireRequest = request
        guard let stale else { return wireRequest }
        wireRequest.cachePolicy = .reloadIgnoringLocalCacheData
        let hasETag = stale.etag.map(ETagStore.isValid) ?? false
        if !hasETag, let lastModified = stale.lastModified, parseHTTPDate(lastModified) != nil {
            wireRequest.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        return wireRequest
    }

    static func mediaData(
        for request: URLRequest, stale: StaleCopy?, priority: ArtworkPriority, cache: URLCache
    ) async throws -> Data {
        guard let url = request.url else { throw YTMError.blocked }
        let cacheRequest = URLRequest(url: url)
        let wireRequest = revalidationRequest(for: request, stale: stale)
        // Offline saves skip HTTP.media so URLCache doesn't write to SQLite only to delete it moments later
        let session = priority.cachesResponse ? HTTP.media : HTTP.api
        switch try await HTTP.conditionalData(
            for: wireRequest, etag: stale?.etag, session: session, limit: maxTransferBytes, configure: priority.configure
        ) {
        case .notModified(let http):
            guard let stale else { throw YTMError(status: 304) }
            if priority.cachesResponse, let refreshed = refreshedResponse(from: stale, notModified: http) {
                cache.storeCachedResponse(refreshed, for: cacheRequest)
            }
            return stale.data
        case .modified(let data, let http):
            guard http.statusCode == 200, !data.isEmpty else {
                cache.removeCachedResponse(for: cacheRequest)
                throw YTMError.unreadable
            }
            if priority.cachesResponse, wireRequest.cachePolicy == .reloadIgnoringLocalCacheData {
                cache.storeCachedResponse(CachedURLResponse(response: http, data: data), for: cacheRequest)
            }
            return data
        }
    }

    /// `requested(url, edge:maxWidth:)`, or nil if its host isn't on the allowlist.
    static func requestURL(_ url: String, edge: Int, maxWidth: Int? = nil) -> URL? {
        ResolvedURL(url).requestURL(edge: edge, maxWidth: maxWidth)
    }

    /// Google FIFE renders any size, banners use server-side face-aware crop at quantised dimensions,
    /// wide URLs without a width ask by height alone, and squares use `Thumbnail.resized`
    static func requested(_ url: String, edge: Int, maxWidth: Int? = nil) -> String {
        ResolvedURL(url).requested(edge: edge, maxWidth: maxWidth)
    }

    private static func source(_ data: Data) -> (CGImageSource, Int, Int)? {
        let start = data.startIndex
        // ImageIO can call a half-downloaded JPEG complete, so look for the end marker anywhere as metadata may trail it
        if data.count >= 2, data[start] == 0xff, data[start + 1] == 0xd8 {
            let end = data.endIndex
            let endsWithEOI = data[end - 2] == 0xff && data[end - 1] == 0xd9
            if !endsWithEOI, data.range(of: Self.jpegEOI, options: .backwards) == nil { return nil }
        }
        // Check RIFF WebP declared payload length so truncated WebP frames aren't decoded or cached
        if data.count >= 4,
           data[start] == 0x52, data[start + 1] == 0x49, data[start + 2] == 0x46, data[start + 3] == 0x46 {
            guard data.count >= 12 else { return nil }
            if data[start + 8] == 0x57, data[start + 9] == 0x45, data[start + 10] == 0x42, data[start + 11] == 0x50 {
                let riffSize = UInt64(data[start + 4])
                    | (UInt64(data[start + 5]) << 8)
                    | (UInt64(data[start + 6]) << 16)
                    | (UInt64(data[start + 7]) << 24)
                guard UInt64(data.count) >= riffSize + 8 else { return nil }
            }
        }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maxPixels / height
        else { return nil }
        return (source, width, height)
    }

    /// The view crops to fill, so the shorter side needs to reach the edge drawn
    static func decode(_ data: Data, edge: Int, maxWidth: Int? = nil) -> CGImage? {
        guard let (source, width, height) = source(data) else { return nil }
        let shorter = max(min(width, height), 1)
        let longer = max(width, height)
        let longest = shorter > edge ? (longer * edge + shorter - 1) / shorter : longer
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // An extreme shape is bounded too, as a song file's own picture may be any
            kCGImageSourceThumbnailMaxPixelSize: min(max(longest, 1), edge * 4),
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        guard let maxWidth, maxWidth > 0, image.width > maxWidth else { return image }
        return middle(of: image, width: maxWidth) ?? image
    }

    /// Downscales a larger in-memory image so its shorter side matches `edge` without touching the network
    public static func scaleDown(_ image: CGImage, edge: Int) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        let shorter = min(width, height)
        guard shorter > edge else { return image }
        let targetW = max(1, (width * edge + shorter / 2) / shorter)
        let targetH = max(1, (height * edge + shorter / 2) / shorter)
        let maxSide = edge * 4
        let (outW, outH): (Int, Int)
        if max(targetW, targetH) > maxSide {
            let longer = max(width, height)
            outW = max(1, (width * maxSide + longer / 2) / longer)
            outH = max(1, (height * maxSide + longer / 2) / longer)
        } else {
            (outW, outH) = (targetW, targetH)
        }
        guard let context = bitmapContext(like: image, width: outW, height: outH) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        return context.makeImage()
    }

    /// Drawn into a bitmap of its own, as `cropping(to:)` would keep the whole decode alive behind the cut.
    private static func middle(of image: CGImage, width: Int) -> CGImage? {
        guard let context = bitmapContext(like: image, width: width, height: image.height) else { return nil }
        let left = (image.width - width) / 2
        context.draw(image, in: CGRect(x: -left, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    private static func bitmapContext(like image: CGImage, width: Int, height: Int) -> CGContext? {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        // An opaque photograph stays opaque, so it is drawn without blending.
        let alpha: CGImageAlphaInfo = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
            ? .noneSkipFirst : .premultipliedFirst
        guard let space else { return nil }
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: alpha.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
    }
}
