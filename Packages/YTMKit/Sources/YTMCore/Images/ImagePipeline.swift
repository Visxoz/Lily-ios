import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

/// Artwork decoded off the main actor at the size shown, from memory, then the downloads' artwork, then
/// `HTTP.media`'s disk URL cache, then the network.
public final class ImagePipeline: Sendable {
    public static let shared = ImagePipeline()

    /// Now Playing's artwork (the phone's width less its margins, at 3x), shared with the lock screen's decode.
    public static let playerEdge = 1080
    /// Any artwork drawn 56 points or smaller (at 3x), so a row's copy, the mini player's and the prefetched one
    /// share one decode.
    public static let smallEdge = 168

    /// In bytes: enough for a Home feed's cards and the player's 1080-pixel copy to outlast a scroll.
    static let memoryLimit = 96 << 20
    /// In the background nothing draws, so room for the playing song's player and row copies and the next song's,
    /// which StreamPrefetcher decodes for the lock screen, at 4.5 MB each at 1080 pixels over Windows's whole 2 MB
    static let hiddenLimit = 10 << 20
    /// Prefetches at once per page, matching the media session's per-host limit
    private static let prefetchWidth = 8
    private static let log = Logger(subsystem: "Lily", category: "ImagePipeline")
    /// Downloaded songs' artwork, at the player's size, which serves every smaller one.
    private static let kept = artwork(in: FileStore.shared.downloads)
    /// Past this a picture isn't decoded, as one declaring a huge size would need hundreds of MB
    static let maxPixels = 40_000_000
    /// How long the URL cache's copy is used before it is fetched again, as artwork can change under the same URL.
    private static let maxAge: TimeInterval = 30 * 24 * 60 * 60

    let memory = MemoryCache(limit: memoryLimit)
    private let downloads = Downloads()

    /// Scaled so its shorter side is `pixelEdge` pixels, and cut to `maxWidth` about its middle where wider (a
    /// banner filling a frame narrower than the photograph); nil when it can't be had or the caller was cancelled.
    public func image(for url: String, pixelEdge: Int, maxWidth: Int? = nil) async -> CGImage? {
        let key = Self.key(url, pixelEdge, maxWidth: maxWidth)
        if let image = memory[key] { return image }
        return await downloads.image(for: key) { [memory] in
            // Another request may have finished it since the check above.
            if let image = memory[key] { return image }
            guard let image = await Self.fetch(url, edge: pixelEdge, maxWidth: maxWidth) else { return nil }
            memory.insert(image, for: key)
            return image
        }
    }

    /// Empties memory but for playing's player and row copies, shown on return, held to hiddenLimit in the background
    /// Artwork on screen stays as its views hold it, so only what Back or a scroll reuses is read from disk again
    public func setHidden(_ hidden: Bool, keeping playing: String? = nil) {
        memory.setLimit(hidden ? Self.hiddenLimit : Self.memoryLimit, keeping: Self.playingKeys(playing))
    }

    /// As `setHidden` empties it, leaving the limit, for a memory warning, which may come in either state.
    public func purge(keeping playing: String? = nil) {
        memory.removeAll(keeping: Self.playingKeys(playing))
    }

    private static func playingKeys(_ playing: String?) -> [String] {
        playing.map { url in [playerEdge, smallEdge].map { key(url, $0) } } ?? []
    }

    /// Without fetching.
    public func cachedImage(for url: String, pixelEdge: Int, maxWidth: Int? = nil) -> CGImage? {
        memory[Self.key(url, pixelEdge, maxWidth: maxWidth)]
    }

    /// Into the disk URL cache without decoding, so memory stays bounded. Nothing more starts once cancelled.
    public func prefetch(_ urls: [String], pixelEdge: Int) async {
        var seen = Set<String>()
        let wanted = urls.map { (url: $0, key: Self.key($0, pixelEdge)) }
            .filter { memory[$0.key] == nil && seen.insert($0.key).inserted }
        await wanted.concurrently(Self.prefetchWidth) { [downloads] art -> Void in
            await downloads.prefetch(art.key) { await Self.download(art.url, edge: pixelEdge) }
        } take: { _ in true }
    }

    /// Keeps `url`'s artwork in the `downloads` folder until `keepOnly` lets it go, so it shows offline, else `picture`,
    /// read only when the artwork is gone for good or its host isn't one the app uses
    @concurrent
    public func keep(_ url: String, in downloads: URL, else picture: @Sendable () -> Data? = { nil }) async {
        let folder = Self.artwork(in: downloads)
        let file = Self.keptFile(url, in: folder)
        guard !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return }
        var data: Data?
        if let request = Self.requestURL(url, edge: Self.playerEdge) {
            do {
                data = try await HTTP.data(for: URLRequest(url: request), session: HTTP.media).0
            } catch {
                // A lost connection or a refusal that may pass leaves it for another time
                guard let status = (error as? YTMError)?.status, [404, 410].contains(status) else { return }
            }
        }
        // shortcut: a song sharing the dead URL shows the picture too, key pictures by song should one differ
        // Empty for a picture that won't do, so it isn't read again and `fetch` passes over it
        let kept = data ?? picture().flatMap { Self.decode($0, edge: Self.playerEdge) }.flatMap { Self.jpeg($0) } ?? Data()
        file.save(kept, log: Self.log)
    }

    /// For keeping on disk, or cut to its middle square and scaled while encoding to at most square pixels a side
    public static func jpeg(_ image: CGImage, square: Int? = nil) -> Data? {
        let side = min(image.width, image.height)
        let middle = CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)
        let data = NSMutableData()
        guard let cut = square == nil ? image : image.cropping(to: middle),
              let jpeg = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        // ImageIO scales a smaller picture up to the size given
        options[kCGImageDestinationImageMaxPixelSize] = square.map { min($0, side) }
        CGImageDestinationAddImage(jpeg, cut, options as CFDictionary)
        return CGImageDestinationFinalize(jpeg) ? data as Data : nil
    }

    @concurrent
    public func keepOnly(_ urls: Set<String>, in downloads: URL) async {
        let folder = Self.artwork(in: downloads)
        let names = Set(urls.map { Self.keptFile($0, in: folder).lastPathComponent })
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where !names.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func artwork(in downloads: URL) -> URL {
        downloads.appending(path: "Artwork", directoryHint: .isDirectory)
    }

    private static func keptFile(_ url: String, in folder: URL = kept) -> URL {
        folder.appending(path: SHA256.hash(data: Data(url.utf8)).hex)
    }

    /// By what is requested, so artwork stored at different sizes shares one decode and download; a cut one by width.
    static func key(_ url: String, _ edge: Int, maxWidth: Int? = nil) -> String {
        let whole = "\(edge):\(requested(url, edge: edge))"
        return maxWidth.map { "\(whole):w\($0)" } ?? whole
    }

    @concurrent
    private static func fetch(_ url: String, edge: Int, maxWidth: Int?) async -> CGImage? {
        if let data = try? Data(contentsOf: keptFile(url)), let image = decode(data, edge: edge, maxWidth: maxWidth) {
            return image
        }
        guard let url = requestURL(url, edge: edge) else {
            log.debug("Skipped artwork from a host the app doesn't use.")
            return nil
        }
        var request = URLRequest(url: url)
        if let kept = inDateCopy(of: &request), let image = decode(kept, edge: edge, maxWidth: maxWidth) { return image }
        do {
            let data = try await mediaData(for: request, delegate: .onDemand)
            try Task.checkCancellation()
            guard let image = decode(data, edge: edge, maxWidth: maxWidth) else {
                log.debug("Undecodable artwork.")
                // Only artwork that decodes is kept.
                HTTP.artworkCache.removeCachedResponse(for: request)
                return nil
            }
            return image
        } catch {
            return nil
        }
    }

    /// For the URL cache to keep, unless it holds it already. The bytes are dropped: `fetch` reads them back from it.
    @concurrent
    private static func download(_ url: String, edge: Int) async {
        guard !FileManager.default.fileExists(atPath: keptFile(url).path(percentEncoded: false)),
              var request = requestURL(url, edge: edge).map({ URLRequest(url: $0) }),
              inDateCopy(of: &request) == nil
        else { return }
        _ = try? await mediaData(for: request, delegate: .prefetch)
    }

    private static func mediaData(for request: URLRequest, delegate: ArtworkDelegate) async throws -> Data {
        guard let url = request.url, HTTP.isAllowed(url) else { throw YTMError.blocked }
        do {
            let (data, response) = try await HTTP.media.data(for: request, delegate: delegate)
            guard let http = response as? HTTPURLResponse else {
                throw YTMError(.network, String(localized: "The server's answer couldn't be read."))
            }
            guard (200..<300).contains(http.statusCode) else { throw YTMError(status: http.statusCode) }
            return data
        } catch let error as URLError {
            throw HTTP.surfaced(error)
        }
    }

    /// The cached copy if under `maxAge` old; an older one is dropped and `request` set to skip the cache.
    private static func inDateCopy(of request: inout URLRequest) -> Data? {
        guard let cached = HTTP.artworkCache.cachedResponse(for: request) else { return nil }
        guard isStale(cached.response, now: .now) else { return cached.data }
        // Removed too, so no other request reads the old copy before the fresh one is stored.
        HTTP.artworkCache.removeCachedResponse(for: request)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return nil
    }

    /// By the date the server sent it; one without a date it can read counts as in date.
    static func isStale(_ response: URLResponse, now: Date) -> Bool {
        guard let sent = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Date"),
              let date = try? Date(sent, strategy: HTTP.date)
        else { return false }
        return now.timeIntervalSince(date) > maxAge
    }

    /// `requested(url, edge:)`, or nil if its host isn't on the allowlist.
    static func requestURL(_ url: String, edge: Int) -> URL? {
        URL(string: requested(url, edge: edge)).flatMap { HTTP.isAllowed($0) ? $0 : nil }
    }

    /// googleusercontent renders any size, so ask for the pixels drawn. A wide banner is asked for by height alone,
    /// keeping the photograph's shape: YouTube's 2.4:1 crop, filling a phone's taller header, would be cut to a sliver.
    static func requested(_ url: String, edge: Int) -> String {
        guard isWide(url), let eq = url.lastIndex(of: "=") else { return Thumbnail.resized(url, edge: edge) }
        return "\(url[..<eq])=h\(edge)-l90-rj"
    }

    /// A googleusercontent URL's size, as `=w1440-h600-p-l90-rj`, names a width and height that differ.
    static func isWide(_ url: String) -> Bool {
        guard url.contains("googleusercontent.com"), let eq = url.lastIndex(of: "=") else { return false }
        let size = url[url.index(after: eq)...].split(separator: "-", maxSplits: 2)
        guard size.count >= 2, size[0].first == "w", size[1].first == "h",
              let width = Int(size[0].dropFirst()), let height = Int(size[1].dropFirst())
        else { return false }
        return width != height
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

    /// Drawn into a bitmap of its own, as `cropping(to:)` would keep the whole decode alive behind the cut.
    private static func middle(of image: CGImage, width: Int) -> CGImage? {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        // An opaque photograph stays opaque, so it is drawn without blending.
        let alpha: CGImageAlphaInfo = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) ? .noneSkipFirst : .premultipliedFirst
        guard let space,
              let context = CGContext(
                  data: nil, width: width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: alpha.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { return nil }
        let left = (image.width - width) / 2
        context.draw(image, in: CGRect(x: -left, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}

/// Sets task priority so visible artwork beats prefetches, while keeping the host allowlist on redirects
final class ArtworkDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let onDemand = ArtworkDelegate(priority: URLSessionTask.highPriority)
    static let prefetch = ArtworkDelegate(priority: URLSessionTask.lowPriority)

    let priority: Float

    private init(priority: Float) {
        self.priority = priority
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        task.priority = priority
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        request.url.map { HTTP.isAllowed($0) } == true ? request : nil
    }
}
