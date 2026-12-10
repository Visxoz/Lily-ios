import CoreGraphics
import Foundation

final class MemoryCache: @unchecked Sendable {
    // `@unchecked`: NSCache is thread-safe, and this holds nothing else.
    private let cache = NSCache<NSString, CGImage>()

    init(limit: Int) {
        cache.totalCostLimit = limit
    }

    subscript(key: String) -> CGImage? {
        cache.object(forKey: key as NSString)
    }

    /// A lower limit needn't evict anything, nor in any set order, so lowering it empties the cache but for `kept`.
    /// The limit drops first, so an image a fetch inserts meanwhile is held to it.
    func setLimit(_ limit: Int, keeping kept: [String] = []) {
        let lowered = limit < cache.totalCostLimit
        let keep = lowered ? held(kept) : []
        cache.totalCostLimit = limit
        if lowered { refill(keep) }
    }

    func removeAll(keeping kept: [String]) {
        refill(held(kept))
    }

    private func held(_ keys: [String]) -> [(String, CGImage)] {
        keys.compactMap { key in self[key].map { (key, $0) } }
    }

    private func refill(_ keep: [(String, CGImage)]) {
        cache.removeAllObjects()
        for (key, image) in keep { insert(image, for: key) }
    }

    func insert(_ image: CGImage, for key: String) {
        cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }
}

/// Downloads under way, each shared by everyone waiting for its image.
actor Downloads {
    private struct Download {
        /// Its starter's ID, so a cancelled download that ends late never answers a newer one's waiters.
        let id: UInt64
        let task: Task<Void, Never>
        /// The in-flight prefetch this download attached to, cleared once released
        var prefetchID: UInt64?
        /// Told the result when it comes, or nil if they stop waiting.
        var waiters: [UInt64: CheckedContinuation<CGImage?, Never>]
    }

    private struct Prefetch {
        let id: UInt64
        let task: Task<Void, Never>
        /// False once the prefetch caller cancels, letting the task stop as soon as no on-demand waiter remains
        var callerActive: Bool
        var attached: Int
    }

    private var downloads: [String: Download] = [:]
    /// A request for an image being prefetched waits for that download, then reads it from the URL cache rather than
    /// fetching it twice.
    private var prefetches: [String: Prefetch] = [:]
    private var nextID: UInt64 = 0

    /// Starts `load` unless the image is on its way. A cancelled caller gets nil at once; the download stops with the
    /// last.
    func image(for key: String, load: @escaping @Sendable () async -> CGImage?) async -> CGImage? {
        let id = nextID
        nextID += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Still on this actor: `leave` can only run once this has registered the waiter.
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else if downloads[key] != nil {
                    downloads[key]?.waiters[id] = continuation
                } else {
                    let prefetch: (id: UInt64, task: Task<Void, Never>)?
                    if var active = prefetches[key] {
                        active.attached += 1
                        prefetches[key] = active
                        prefetch = (active.id, active.task)
                    } else {
                        prefetch = nil
                    }
                    let task = Task { [weak self] in
                        if let prefetch {
                            await prefetch.task.value
                            await self?.detachPrefetch(forDownload: id, key: key)
                        }
                        guard !Task.isCancelled else { return }
                        let image = await load()
                        await self?.finish(key, id: id, with: image)
                    }
                    downloads[key] = Download(
                        id: id, task: task, prefetchID: prefetch?.id, waiters: [id: continuation]
                    )
                }
            }
        } onCancel: {
            Task { await self.leave(key, id: id) }
        }
    }

    /// Starts `download` unless the image is on its way already, cancelling it if the caller stops with no view waiting
    func prefetch(_ key: String, download: @escaping @Sendable () async -> Void) async {
        guard !Task.isCancelled, downloads[key] == nil, prefetches[key] == nil else { return }
        let id = nextID
        nextID += 1
        let task = Task { [weak self] in
            await download()
            await self?.finishPrefetch(key, id: id)
        }
        prefetches[key] = Prefetch(id: id, task: task, callerActive: true, attached: 0)
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.cancelPrefetch(key, id: id) }
        }
    }

    func prefetchState(_ key: String) -> (callerActive: Bool, attached: Int)? {
        prefetches[key].map { ($0.callerActive, $0.attached) }
    }

    private func finish(_ key: String, id: UInt64, with image: CGImage?) {
        guard downloads[key]?.id == id, let download = downloads.removeValue(forKey: key) else { return }
        if let prefetchID = download.prefetchID {
            releasePrefetch(key, id: prefetchID)
        }
        for waiter in download.waiters.values { waiter.resume(returning: image) }
    }

    private func leave(_ key: String, id: UInt64) {
        guard let waiter = downloads[key]?.waiters.removeValue(forKey: id) else { return }
        waiter.resume(returning: nil)
        if downloads[key]?.waiters.isEmpty == true,
           let download = downloads.removeValue(forKey: key) {
            download.task.cancel()
            if let prefetchID = download.prefetchID {
                releasePrefetch(key, id: prefetchID)
            }
        }
    }

    private func detachPrefetch(forDownload downloadID: UInt64, key: String) {
        guard downloads[key]?.id == downloadID, let prefetchID = downloads[key]?.prefetchID else { return }
        downloads[key]?.prefetchID = nil
        releasePrefetch(key, id: prefetchID)
    }

    private func cancelPrefetch(_ key: String, id: UInt64) {
        guard var prefetch = prefetches[key], prefetch.id == id else { return }
        prefetch.callerActive = false
        if prefetch.attached == 0 {
            prefetches.removeValue(forKey: key)
            prefetch.task.cancel()
        } else {
            prefetches[key] = prefetch
        }
    }

    private func releasePrefetch(_ key: String, id: UInt64) {
        guard var prefetch = prefetches[key], prefetch.id == id else { return }
        prefetch.attached = max(0, prefetch.attached - 1)
        if !prefetch.callerActive && prefetch.attached == 0 {
            prefetches.removeValue(forKey: key)
            prefetch.task.cancel()
        } else {
            prefetches[key] = prefetch
        }
    }

    private func finishPrefetch(_ key: String, id: UInt64) {
        guard prefetches[key]?.id == id else { return }
        prefetches.removeValue(forKey: key)
    }
}

extension ImagePipeline {
    /// How long the URL cache's copy is used before revalidating, as Google FIFE URLs are content-addressed
    static let maxAge: TimeInterval = 90 * 24 * 60 * 60

    /// Sendable snapshot of an expired `CachedURLResponse` so `CachedURLResponse` never crosses async boundaries
    struct StaleCopy: Sendable {
        let url: URL
        let headers: [String: String]
        let data: Data

        var etag: String? {
            headers.first { $0.key.caseInsensitiveCompare("ETag") == .orderedSame }?.value
        }

        init?(cached: CachedURLResponse) {
            guard let http = cached.response as? HTTPURLResponse, let url = http.url else { return nil }
            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let k = key as? String, let v = value as? String { headers[k] = v }
            }
            self.url = url
            self.headers = headers
            self.data = cached.data
        }

        init(url: URL, headers: [String: String], data: Data) {
            self.url = url
            self.headers = headers
            self.data = data
        }
    }

    enum CacheLookup {
        case fresh(Data)
        case stale(StaleCopy)
        case miss

        var stale: StaleCopy? {
            if case .stale(let copy) = self { copy } else { nil }
        }
    }

    static func cacheLookup(for request: URLRequest, in cache: URLCache, now: Date = .now) -> CacheLookup {
        guard let cached = cache.cachedResponse(for: request) else { return .miss }
        guard isStale(cached.response, now: now) else { return .fresh(cached.data) }
        return StaleCopy(cached: cached).map { .stale($0) } ?? .miss
    }

    /// By the date the server sent it, one without a date it can read counts as in date
    static func isStale(_ response: URLResponse, now: Date) -> Bool {
        guard let sent = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Date"),
              let date = try? Date(sent, strategy: HTTP.date)
        else { return false }
        return now.timeIntervalSince(date) > maxAge
    }

    /// Framing headers on a 304 describe the empty 304 body rather than the cached 200 payload
    private static let ignored304Headers: Set<String> = [
        "content-length", "transfer-encoding", "content-encoding", "content-range",
    ]

    /// Rebuilds a cached 200 response from a 304 so the entry's age resets with zero body bytes transferred
    static func refreshedResponse(
        from stale: StaleCopy, notModified: HTTPURLResponse, now: Date = .now
    ) -> CachedURLResponse? {
        var headers = stale.headers
        // Drop the expired Date first so a 304 without one still resets the entry's age
        for key in headers.keys where key.caseInsensitiveCompare("Date") == .orderedSame {
            headers.removeValue(forKey: key)
        }
        for (key, value) in notModified.allHeaderFields {
            guard let k = key as? String, let v = value as? String,
                  !Self.ignored304Headers.contains(k.lowercased())
            else { continue }
            for existing in headers.keys where existing.caseInsensitiveCompare(k) == .orderedSame {
                headers.removeValue(forKey: existing)
            }
            headers[k] = v
        }
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("Date") == .orderedSame }) {
            headers["Date"] = now.formatted(HTTP.httpDateFormat)
        }
        guard let response = HTTPURLResponse(
            url: stale.url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers
        ) else { return nil }
        return CachedURLResponse(response: response, data: stale.data)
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
