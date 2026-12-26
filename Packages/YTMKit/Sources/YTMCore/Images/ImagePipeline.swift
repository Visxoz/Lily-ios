import CoreGraphics
import CryptoKit
import Foundation
import os
import Synchronization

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
    static let log = Logger(subsystem: "Lily", category: "ImagePipeline")
    /// Downloaded songs' artwork, at the player's size, which serves every smaller one.
    static let kept = artwork(in: FileStore.shared.downloads)
    /// Past this a picture isn't decoded, as one declaring a huge size would need hundreds of MB
    static let maxPixels = 40_000_000
    // Stop oversized transfers before ImageIO gets a look at the pixel count
    static let maxTransferBytes = 16 << 20
    static let jpegEOI = Data([0xff, 0xd9])

    typealias DataLoader = @Sendable (URLRequest, StaleCopy?, ArtworkPriority, URLCache) async throws -> Data

    struct KeptIndex {
        var folders: [String: Set<String>] = [:]
        /// Monotonic across every folder mutation so a stale scan can never suffer an ABA match
        var generation: UInt64 = 0
    }

    let memory: MemoryCache
    let cache: URLCache
    let keptFolder: URL
    let keptFolderKey: String
    let transfers: ArtworkTransfers
    private let downloads = Joined<String, CGImage?>()
    let keeping = Joined<String, Void>()
    private let tierKeys = Mutex([String: [String]]())
    /// Lazily populated filename index per offline artwork folder so cache misses skip disk checks
    let keptIndex = Mutex(KeptIndex())

    init(
        cache: URLCache = HTTP.artworkCache,
        keptFolder: URL = ImagePipeline.kept,
        loader: @escaping DataLoader = ImagePipeline.mediaData
    ) {
        self.memory = MemoryCache(limit: Self.memoryLimit)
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
    public static func quantised(_ pixels: Int) -> Int {
        let clamped = min(max(pixels, 64), 2048)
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
        let edge = maxWidth == nil ? Self.canonicalEdge(for: pixelEdge) : pixelEdge
        let key = memoryKey(for: url, pixelEdge: edge, maxWidth: maxWidth)
        if let image = memory[key] { return image }
        return await load(key, priority: priority, on: downloads) { [self] in
            if let image = memory[key] { return image }
            let image = await fetch(ResolvedURL(url), edge: edge, maxWidth: maxWidth, priority: priority)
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
        memory.reset(limit: hidden ? Self.hiddenLimit : Self.memoryLimit, keeping: Self.playingKeys(playing))
    }

    /// As `setHidden` empties it, leaving the limit, for a memory warning, which may come in either state.
    public func purge(keeping playing: String? = nil) {
        tierKeys.withLock { $0.removeAll() }
        memory.reset(keeping: Self.playingKeys(playing))
    }

    private static func playingKeys(_ playing: String?) -> [String] {
        playing.map { url in [playerEdge, smallEdge].map { key(url, $0) } } ?? []
    }

    /// Without fetching or touching disk
    public func cachedImage(for url: String, pixelEdge: Int, maxWidth: Int? = nil) -> CGImage? {
        memory[memoryKey(for: url, pixelEdge: pixelEdge, maxWidth: maxWidth)]
    }

    private func memoryKey(for url: String, pixelEdge: Int, maxWidth: Int?) -> String {
        if let maxWidth { return Self.key(url, pixelEdge, maxWidth: maxWidth) }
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
    /// Eight at once matches the media session's per-host limit
    public func prefetch(_ urls: [String], pixelEdge: Int, width: Int = 8) async {
        let edge = Self.canonicalEdge(for: pixelEdge)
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
        await wanted.concurrently(width) { [self] art -> Void in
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

    private static func largerTiers(than edge: Int) -> ArraySlice<Int> {
        canonicalTiers.drop { $0 <= edge }
    }

    struct ResolvedURL: Sendable {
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

        /// Google FIFE renders any size, banners use server-side face-aware crop at quantised dimensions,
        /// wide URLs without a width ask by height alone, and squares use `Thumbnail.resized`
        func requested(edge: Int, maxWidth: Int? = nil) -> String {
            guard let eq = fife else { return normalised }
            if let maxWidth {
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

        /// Artwork that comes in one size has the same URL at every tier, so those matching `exact` drop out
        func largerURLs(than edge: Int, besides exact: URL) -> [URL] {
            ImagePipeline.largerTiers(than: edge).compactMap { tier in
                requestURL(edge: tier).flatMap { $0 == exact ? nil : $0 }
            }
        }

        func key(edge: Int, maxWidth: Int? = nil) -> String {
            if let maxWidth {
                let h = ImagePipeline.quantised(edge), w = ImagePipeline.quantised(maxWidth)
                return "\(h):\(requested(edge: edge, maxWidth: maxWidth)):w\(w)"
            }
            return "\(edge):\(requested(edge: edge))"
        }
    }

    static func hashedName(_ key: String) -> String {
        var copy = key
        var hasher = SHA256()
        copy.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        return hasher.finalize().hex
    }

    static func hashedFile(_ key: String, in folder: URL) -> URL {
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
    /// A banner is cropped by the server for its own size, so it never borrows a larger tier
    private func localVariant(_ resolved: ResolvedURL, edge: Int, maxWidth: Int? = nil) -> LocalVariant {
        if maxWidth == nil {
            for tier in Self.largerTiers(than: edge) {
                if let larger = memory[resolved.key(edge: tier)] {
                    return .image(Self.scaleDown(larger, edge: edge) ?? larger)
                }
            }
        }
        if let data = readKept(resolved, in: keptFolder),
           let image = Self.decode(data, edge: edge, maxWidth: maxWidth) {
            return .image(image)
        }
        guard let exactURL = resolved.requestURL(edge: edge, maxWidth: maxWidth) else {
            return .miss(requestURL: nil, lookup: .miss, fallbackStale: nil, failedFreshDecode: false)
        }
        let exactRequest = URLRequest(url: exactURL)
        let exactLookup = Self.cacheLookup(for: exactRequest, in: cache)
        var failedFreshDecode = false
        if case .fresh(let data) = exactLookup {
            if let image = Self.decode(data, edge: edge, maxWidth: maxWidth) { return .image(image) }
            cache.removeCachedResponse(for: exactRequest)
            failedFreshDecode = true
        }
        var fallbackStale = exactLookup.stale
        if maxWidth == nil {
            for tierURL in resolved.largerURLs(than: edge, besides: exactURL) {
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
        let failedFreshDecode: Bool
        switch localVariant(resolved, edge: decodeEdge, maxWidth: decodeMaxWidth) {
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
        let prefetch = priority !== ArtworkPriority.onDemand
        var baseRequest = Self.request(for: requestURL, prefetch: prefetch)
        if failedFreshDecode {
            // Bypass URLCache so corrupt cached bytes recover over the network on the first load
            baseRequest.cachePolicy = .reloadIgnoringLocalCacheData
        }
        let larger = maxWidth == nil ? resolved.largerURLs(than: edge, besides: requestURL) : []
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
        let larger = resolved.largerURLs(than: edge, besides: requestURL)
        for url in larger {
            if case .fresh = Self.cacheLookup(for: URLRequest(url: url), in: cache) { return }
        }
        _ = try? await transfers.data(for: request, stale: lookup.stale, use: .prefetch(larger: larger))
    }
}
