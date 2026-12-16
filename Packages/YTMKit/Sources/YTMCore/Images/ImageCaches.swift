import CoreGraphics
import Foundation
import Synchronization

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
        let delegate: ArtworkDelegate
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
                        active.delegate.promote()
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
    func prefetch(_ key: String, download: @escaping @Sendable (ArtworkDelegate) async -> Void) async {
        guard !Task.isCancelled, downloads[key] == nil, prefetches[key] == nil else { return }
        let id = nextID
        nextID += 1
        let delegate = ArtworkDelegate.prefetch
        let task = Task { [weak self] in
            await download(delegate)
            await self?.finishPrefetch(key, id: id)
        }
        prefetches[key] = Prefetch(id: id, task: task, delegate: delegate, callerActive: true, attached: 0)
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
              let date = parseHTTPDate(sent)
        else { return false }
        return now.timeIntervalSince(date) > maxAge
    }

    private enum FastHTTPDate {
        case parsed(Date)
        case invalid
        case unmatched
    }

    /// Parses fixed 29-byte RFC 7231 GMT dates strictly without ICU overhead, falling back to `HTTP.date` for other shapes
    static func parseHTTPDate(_ text: String) -> Date? {
        switch parseRFC7231GMT(text) {
        case .parsed(let date): date
        case .invalid: nil
        case .unmatched: try? Date(text, strategy: HTTP.date)
        }
    }

    private static func parseRFC7231GMT(_ text: String) -> FastHTTPDate {
        var copy = text
        return copy.withUTF8 { bytes -> FastHTTPDate in
            guard bytes.count == 29 else { return .unmatched }
            // "Sun, 06 Nov 1994 08:49:37 GMT"
            guard bytes[3] == 44, bytes[4] == 32, bytes[7] == 32, bytes[11] == 32, bytes[16] == 32,
                  bytes[19] == 58, bytes[22] == 58, bytes[25] == 32,
                  bytes[26] == 71, bytes[27] == 77, bytes[28] == 84
            else { return .unmatched }
            switch (bytes[0], bytes[1], bytes[2]) {
            case (77, 111, 110), (84, 117, 101), (87, 101, 100), (84, 104, 117),
                 (70, 114, 105), (83, 97, 116), (83, 117, 110):
                break
            default:
                return .invalid
            }
            func two(_ at: Int) -> Int? {
                let a = bytes[at], b = bytes[at + 1]
                guard a >= 48, a <= 57, b >= 48, b <= 57 else { return nil }
                return Int(a - 48) * 10 + Int(b - 48)
            }
            guard let day = two(5), let yHi = two(12), let yLo = two(14),
                  let hour = two(17), let minute = two(20), let second = two(23),
                  hour <= 23, minute <= 59, second <= 59
            else { return .invalid }
            let month: Int
            switch (bytes[8], bytes[9], bytes[10]) {
            case (74, 97, 110): month = 1
            case (70, 101, 98): month = 2
            case (77, 97, 114): month = 3
            case (65, 112, 114): month = 4
            case (77, 97, 121): month = 5
            case (74, 117, 110): month = 6
            case (74, 117, 108): month = 7
            case (65, 117, 103): month = 8
            case (83, 101, 112): month = 9
            case (79, 99, 116): month = 10
            case (78, 111, 118): month = 11
            case (68, 101, 99): month = 12
            default: return .invalid
            }
            let year = yHi * 100 + yLo
            let isLeap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
            let maxDay = switch month {
            case 2: isLeap ? 29 : 28
            case 4, 6, 9, 11: 30
            default: 31
            }
            guard day >= 1, day <= maxDay else { return .invalid }
            let y = month <= 2 ? year - 1 : year
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            let days = era * 146_097 + doe - 719_468
            return .parsed(Date(timeIntervalSince1970: Double(days * 86_400 + hour * 3_600 + minute * 60 + second)))
        }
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
    // Only this transfer should be promoted when a view starts waiting for it
    static var prefetch: ArtworkDelegate { ArtworkDelegate(priority: URLSessionTask.lowPriority) }

    private struct State {
        var priority: Float
        weak var task: URLSessionTask?
    }

    private let state: Mutex<State>
    var priority: Float { state.withLock(\.priority) }

    private init(priority: Float) {
        state = Mutex(State(priority: priority))
    }

    func promote() {
        let task = state.withLock { state in
            state.priority = URLSessionTask.highPriority
            return state.task
        }
        task?.priority = URLSessionTask.highPriority
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        if self === Self.onDemand {
            task.priority = URLSessionTask.highPriority
            return
        }
        // Promotion may happen on either side of task creation
        task.priority = URLSessionTask.lowPriority
        let priority = state.withLock { state in
            state.task = task
            return state.priority
        }
        if priority == URLSessionTask.highPriority { task.priority = priority }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        HTTP.allowedRedirect(request)
    }
}
