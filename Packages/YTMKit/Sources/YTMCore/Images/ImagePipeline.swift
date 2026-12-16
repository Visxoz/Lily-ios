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

    typealias DataLoader = @Sendable (URLRequest, StaleCopy?, ArtworkDelegate, URLCache) async throws -> Data

    let memory: MemoryCache
    private let cache: URLCache
    private let keptFolder: URL
    let transfers: ArtworkTransfers
    private let downloads = Downloads()
    private let keeping = Joined<String, Void>()
    private let tierKeys = Mutex([String: [String]]())

    init(
        memoryLimit: Int = ImagePipeline.memoryLimit,
        cache: URLCache = HTTP.artworkCache,
        keptFolder: URL = ImagePipeline.kept,
        loader: @escaping DataLoader = ImagePipeline.mediaData
    ) {
        self.memory = MemoryCache(limit: memoryLimit)
        self.cache = cache
        self.keptFolder = keptFolder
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
        let (edge, cut) = Self.resolve(pixelEdge, maxWidth: maxWidth)
        let resolved = ResolvedURL(url)
        let key = resolved.key(edge: edge, maxWidth: cut)
        if let image = memory[key] { return image }
        return await downloads.image(for: key) { [self] in
            // Another request may have finished it since the check above.
            if let image = self.memory[key] { return image }
            guard let image = await self.fetch(resolved, edge: edge, maxWidth: cut) else { return nil }
            self.memory.insert(image, for: key)
            return image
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
        if let maxWidth, maxWidth > 0 { return memory[Self.key(url, pixelEdge, maxWidth: maxWidth)] }
        return memory[keys(for: url)[Self.tierIndex(for: pixelEdge)]]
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
        let resolved = ResolvedURL(url)
        let key = resolved.key(edge: edge)
        if let image = memory[key] { return image }
        let image: CGImage? = switch localVariant(resolved, edge: edge) {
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
        let larger = Self.largerTiers(than: edge)
        let limit = max(1, min(width, Self.prefetchWidth))
        var seen = Set<String>()
        var wanted: [(resolved: ResolvedURL, key: String)] = []
        wanted.reserveCapacity(urls.count)
        for url in urls {
            if Task.isCancelled { return }
            // A long prefetch must leave the visible rows' tier keys in place
            let resolved = ResolvedURL(url)
            let key = resolved.key(edge: edge)
            guard seen.insert(key).inserted, memory[key] == nil,
                  !larger.contains(where: { memory[resolved.key(edge: $0)] != nil }) else { continue }
            wanted.append((resolved, key))
        }
        await wanted.concurrently(limit) { [self] art -> Void in
            await self.downloads.prefetch(art.key) { delegate in
                await self.download(art.resolved, edge: edge, delegate: delegate)
            }
        } take: { _ in true }
    }

    /// Keeps `url`'s artwork in the `downloads` folder until `keepOnly` lets it go, so it shows offline
    @concurrent
    package func keep(_ url: String, in downloads: URL) async {
        let folder = Self.artwork(in: downloads)
        let key = Self.hashedFile(Thumbnail.canonicalKey(url), in: folder).path(percentEncoded: false)
        _ = try? await keeping.value(for: key) { [cache, transfers] in
            let file = Self.keptFile(url, in: folder)
            guard !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return }
            if let requestURL = Self.requestURL(url, edge: Self.playerEdge) {
                let baseRequest = URLRequest(url: requestURL)
                let lookup = Self.cacheLookup(for: baseRequest, in: cache)
                let data: Data
                if case .fresh(let cached) = lookup {
                    data = cached
                } else {
                    do {
                        data = try await transfers.data(for: baseRequest, stale: lookup.stale, delegate: .prefetch, saving: true)
                    } catch {
                        // A lost connection or a refusal that may pass leaves it for another time
                        guard let status = (error as? YTMError)?.status, [404, 410].contains(status) else { return }
                        data = Data()
                    }
                }
                // Release the duplicate only once the offline copy is safely on disk
                if file.save(data, log: Self.log), !data.isEmpty {
                    cache.removeCachedResponse(for: baseRequest)
                }
            } else {
                file.save(Data(), log: Self.log)
            }
        }
    }

    /// True when offline artwork for `url` is already saved in `downloads`
    package func hasKept(_ url: String, in downloads: URL) -> Bool {
        let file = Self.keptFile(url, in: Self.artwork(in: downloads))
        return FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
    }

    /// Decodes embedded audio tag artwork with the pixel-bomb guard and saves it in `downloads`'s artwork folder
    @discardableResult
    package func keepEmbedded(_ data: Data, for url: String, in downloads: URL) -> CGImage? {
        let folder = Self.artwork(in: downloads)
        guard let image = Self.decode(data, edge: Self.playerEdge),
              let jpeg = Self.jpeg(image)
        else { return nil }
        let file = Self.hashedFile(Thumbnail.canonicalKey(url), in: folder)
        return file.save(jpeg, log: Self.log) ? image : nil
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
        guard let entries = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil), !entries.isEmpty else {
            return
        }
        var onDisk = Set(entries.map(\.lastPathComponent))
        var kept = Set<String>()
        for url in urls {
            let canonicalName = Self.hashedName(Thumbnail.canonicalKey(url))
            let legacyName = Self.hashedName(url)
            if legacyName != canonicalName, onDisk.contains(legacyName), !onDisk.contains(canonicalName) {
                let legacy = folder.appending(path: legacyName)
                let canonical = folder.appending(path: canonicalName)
                if (try? files.moveItem(at: legacy, to: canonical)) != nil {
                    onDisk.remove(legacyName)
                    onDisk.insert(canonicalName)
                } else {
                    kept.insert(legacyName)
                }
            }
            kept.insert(canonicalName)
        }
        for name in onDisk where !kept.contains(name) {
            try? files.removeItem(at: folder.appending(path: name))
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
            return Thumbnail.resized(normalised: normalised, eq: eq, edge: edge)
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

    /// Reads offline artwork directly without a prior existence check, ignoring empty tombstones
    private static func readKept(_ resolved: ResolvedURL, in folder: URL) -> Data? {
        let canonicalKey = resolved.canonicalKey
        if let data = try? Data(contentsOf: hashedFile(canonicalKey, in: folder)) {
            return data.isEmpty ? nil : data
        }
        guard canonicalKey != resolved.raw, let data = try? Data(contentsOf: hashedFile(resolved.raw, in: folder)) else {
            return nil
        }
        return data.isEmpty ? nil : data
    }

    private static func hashedName(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).hex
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
        if let data = Self.readKept(resolved, in: keptFolder),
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
    private func fetch(_ resolved: ResolvedURL, edge: Int, maxWidth: Int?) async -> CGImage? {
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
            if let data = Self.readKept(resolved, in: keptFolder),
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
        var baseRequest = Self.request(for: requestURL)
        if failedFreshDecode {
            // Bypass URLCache so corrupt cached bytes recover over the network on the first load
            baseRequest.cachePolicy = .reloadIgnoringLocalCacheData
        }
        do {
            let data = try await transfers.data(for: baseRequest, stale: lookup.stale, delegate: .onDemand)
            try Task.checkCancellation()
            guard let image = Self.decode(data, edge: decodeEdge, maxWidth: decodeMaxWidth) else {
                Self.log.debug("Undecodable artwork.")
                // Only artwork that decodes is kept.
                cache.removeCachedResponse(for: URLRequest(url: requestURL))
                return nil
            }
            return image
        } catch {
            // Offline or timed out, an expired copy on disk beats a placeholder
            guard !Task.isCancelled, let stale = fallbackStale else { return nil }
            return Self.decode(stale.data, edge: decodeEdge, maxWidth: decodeMaxWidth)
        }
    }

    /// Checks `exactURL` and larger FIFE tiers for a non-empty fresh cache hit, returning any exact stale copy on a miss
    private func diskFreshness(_ resolved: ResolvedURL, edge: Int, exactURL: URL) -> (isFresh: Bool, exactStale: StaleCopy?) {
        let exactLookup = Self.cacheLookup(for: URLRequest(url: exactURL), in: cache)
        if case .fresh(let data) = exactLookup, !data.isEmpty {
            return (true, nil)
        }
        if resolved.fife != nil {
            for tier in Self.largerTiers(than: edge) {
                guard let tierURL = resolved.requestURL(edge: tier), tierURL != exactURL else { continue }
                if case .fresh(let data) = Self.cacheLookup(for: URLRequest(url: tierURL), in: cache), !data.isEmpty {
                    return (true, nil)
                }
            }
        }
        return (false, exactLookup.stale)
    }

    /// For the URL cache to keep, unless it or a larger tier is cached already, the bytes are dropped so `fetch` reads them back
    @concurrent
    private func download(_ resolved: ResolvedURL, edge: Int, delegate: ArtworkDelegate) async {
        let canonicalKey = resolved.canonicalKey
        let files = FileManager.default
        if files.fileExists(atPath: Self.hashedFile(canonicalKey, in: keptFolder).path(percentEncoded: false)) { return }
        if canonicalKey != resolved.raw, files.fileExists(atPath: Self.hashedFile(resolved.raw, in: keptFolder).path(percentEncoded: false)) {
            return
        }
        guard let requestURL = resolved.requestURL(edge: edge) else { return }
        let disk = diskFreshness(resolved, edge: edge, exactURL: requestURL)
        guard !disk.isFresh else { return }
        let wireRequest = Self.request(for: requestURL, prefetch: true)
        _ = try? await transfers.data(for: wireRequest, stale: disk.exactStale, delegate: delegate)
    }

    static func request(for url: URL, prefetch: Bool = false) -> URLRequest {
        var request = URLRequest(url: url)
        if prefetch { request.allowsConstrainedNetworkAccess = false }
        return request
    }

    static func mediaData(
        for request: URLRequest, stale: StaleCopy?, delegate: ArtworkDelegate, cache: URLCache
    ) async throws -> Data {
        guard let url = request.url else { throw YTMError.blocked }
        let cacheRequest = URLRequest(url: url)
        var wireRequest = request
        if stale != nil { wireRequest.cachePolicy = .reloadIgnoringLocalCacheData }
        switch try await HTTP.conditionalData(for: wireRequest, etag: stale?.etag, session: HTTP.media, delegate: delegate) {
        case .notModified(let http):
            guard let stale else { throw YTMError(status: 304) }
            if let refreshed = refreshedResponse(from: stale, notModified: http) {
                cache.storeCachedResponse(refreshed, for: cacheRequest)
            }
            return stale.data
        case .modified(let data, let http):
            if wireRequest.cachePolicy == .reloadIgnoringLocalCacheData {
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

    /// Shorter side at most `edge`, orientation applied, decoded now rather than on first draw; then cut to
    /// `maxWidth` about its middle where wider, as the view crops it.
    static func decode(_ data: Data, edge: Int, maxWidth: Int? = nil) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maxPixels / height
        else { return nil }
        // ImageIO bounds the longer side, while the view crops to fill, so the shorter side must reach the edge drawn.
        // Never scaled up.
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
