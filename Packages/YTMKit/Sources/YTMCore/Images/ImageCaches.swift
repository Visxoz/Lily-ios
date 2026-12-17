import CoreGraphics
import Foundation
import Synchronization

/// Holds the most recently drawn covers within a decoded byte budget, the app drops the rest when hidden or
/// warned about memory but keeps the current song for the lock screen
final class MemoryCache: Sendable {
    private struct Cover {
        let image: CGImage
        let cost: Int
    }

    private struct Contents {
        // A full cache of 128 px rows, also a bound on keys for unusually small images
        var covers = LRUCache<String, Cover>(limit: 1_536)
        var bytes = 0
        var limit: Int

        mutating func insert(_ cover: Cover, for key: String) {
            if let old = covers.remove(key) { bytes -= old.cost }
            guard cover.cost <= limit else { return }
            while bytes > limit - cover.cost || covers.count == covers.limit {
                guard let oldest = covers.oldestKey, let removed = covers.remove(oldest) else { break }
                bytes -= removed.cost
            }
            covers.set(cover, for: key)
            bytes += cover.cost
        }
    }

    private let contents: Mutex<Contents>

    init(limit: Int) {
        contents = Mutex(Contents(limit: limit))
    }

    subscript(key: String) -> CGImage? {
        contents.withLock { $0.covers.value(for: key)?.image }
    }

    func insert(_ image: CGImage, for key: String) {
        let (cost, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        guard !overflow, cost > 0 else { return }
        contents.withLock { $0.insert(Cover(image: image, cost: cost), for: key) }
    }

    func setLimit(_ limit: Int, keeping keys: [String]) {
        reset(limit: limit, keeping: keys)
    }

    func removeAll(keeping keys: [String]) {
        reset(limit: nil, keeping: keys)
    }

    private func reset(limit: Int?, keeping keys: [String]) {
        // Release the old images outside the lock so a large purge doesn't hold up a lookup
        _ = contents.withLock { current -> Contents? in
            if let limit, limit >= current.limit {
                current.limit = limit
                return nil
            }
            var next = Contents(limit: limit ?? current.limit)
            for key in keys {
                if let cover = current.covers.peek(key) { next.insert(cover, for: key) }
            }
            swap(&current, &next)
            return next
        }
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

        var lastModified: String? {
            headers.first { $0.key.caseInsensitiveCompare("Last-Modified") == .orderedSame }?.value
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
        let data = cached.data
        guard (cached.response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty, data.count <= maxTransferBytes else {
            cache.removeCachedResponse(for: request)
            return .miss
        }
        guard isStale(cached.response, now: now) else { return .fresh(data) }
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

/// A row can move its prefetch up the queue even after the transfer has started
final class ArtworkPriority: Sendable {
    static let onDemand = ArtworkPriority(priority: URLSessionTask.highPriority)
    // Only this transfer should be promoted when a view starts waiting for it
    static var prefetch: ArtworkPriority { ArtworkPriority(priority: URLSessionTask.lowPriority) }
    // Offline saves write straight to Downloads/Artwork, so skip URLCache's SQLite store
    static var save: ArtworkPriority { ArtworkPriority(priority: URLSessionTask.lowPriority, cachesResponse: false) }

    private struct State {
        var priority: Float
        weak var task: URLSessionTask?
    }

    private let state: Mutex<State>
    let cachesResponse: Bool
    var priority: Float { state.withLock(\.priority) }

    private init(priority: Float, cachesResponse: Bool = true) {
        self.cachesResponse = cachesResponse
        state = Mutex(State(priority: priority))
    }

    func joined<Key, Value>() -> Joined<Key, Value>.Priority {
        self === Self.onDemand ? .normal : .background(promote: promote)
    }

    func promote() {
        let task = state.withLock { state in
            state.priority = URLSessionTask.highPriority
            return state.task
        }
        task?.priority = URLSessionTask.highPriority
    }

    func configure(_ task: URLSessionTask) {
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
}
