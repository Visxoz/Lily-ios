import Foundation
import Synchronization

protocol ByteSource: Sendable {
    /// An upper bound of `Int64.max` asks for the rest of a file of unknown length.
    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error>
    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error>
}

extension ByteSource {
    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error> {
        bytes(of: url, headers: headers, range: range)
    }
}

enum ByteSourceError: Error, Equatable {
    /// The server refused the URL itself, so asking again cannot help, but a fresh URL may.
    case refused
    case status(Int)
    /// The answer doesn't line up with the bytes already held
    case notPartial
    case empty
}

final class HTTPByteSource: ByteSource {
    /// Called at the first request rather than when made, as reading the proxy may touch the Keychain.
    private let proxy: @Sendable (URLSessionConfiguration) -> Void
    private let made = Mutex<URLSession?>(nil)

    init(proxy: @escaping @Sendable (URLSessionConfiguration) -> Void = { _ in }) {
        self.proxy = proxy
    }

    deinit {
        made.withLock { $0 }?.finishTasksAndInvalidate()
    }

    /// The audio cache keeps the files, so nothing is cached or remembered here.
    private var session: URLSession {
        made.withLock { made in
            if let made { return made }
            let configuration = URLSessionConfiguration.default
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.urlCredentialStorage = nil
            configuration.httpCookieStorage = nil
            configuration.httpCookieAcceptPolicy = .never
            configuration.httpShouldSetCookies = false
            // Idle time, first byte included, reset per packet, so a stalled range retries sooner
            configuration.timeoutIntervalForRequest = 10
            proxy(configuration)
            let session = URLSession(configuration: configuration)
            made = session
            return session
        }
    }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        bytes(of: url, headers: headers, range: range, onRedirect: nil)
    }

    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error> {
        let (request, queryRanged) = Self.request(for: url, headers: headers, range: range)
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        let task = session.dataTask(with: request)
        let delegate = RangeDelegate(
            continuation: continuation,
            queryRanged: queryRanged,
            range: range,
            domain: url.host().map(Self.domain),
            onRedirect: onRedirect
        )
        task.delegate = delegate
        continuation.onTermination = { _ in
            delegate.cancel()
            task.cancel()
        }
        task.resume()
        return stream
    }

    /// Bounded googlevideo ranges go in the query instead of a Range header, saving a few ms on cold streams
    static func request(for url: URL, headers: [String: String], range: Range<Int64>) -> (request: URLRequest, queryRanged: Bool) {
        let ranged = queryRangedURL(url, range: range)
        var request = URLRequest(url: ranged ?? url)
        request.assumesHTTP3Capable = ranged != nil || isGooglevideoHTTPS(url)
        for (name, value) in headers {
            if ranged != nil, name.caseInsensitiveCompare("Range") == .orderedSame { continue }
            request.setValue(value, forHTTPHeaderField: name)
        }
        if ranged == nil {
            request.setValue(rangeHeader(range), forHTTPHeaderField: "Range")
        }
        // Keep proxies from compressing already-compressed ranged audio
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return (request, ranged != nil)
    }

    static func rangeHeader(_ range: Range<Int64>) -> String {
        let last = range.upperBound == .max ? "" : String(range.upperBound - 1)
        return "bytes=\(range.lowerBound)-\(last)"
    }

    /// Preserves the percent encoding of every other query item so signed googlevideo URLs stay valid
    static func queryRangedURL(_ url: URL, range: Range<Int64>) -> URL? {
        rangedRedirect(url, range: range, keepBase: false)?.ranged
    }

    /// Rewrites `range` and optionally returns the stripped base URL in one `URLComponents` pass
    static func rangedRedirect(_ url: URL, range: Range<Int64>, keepBase: Bool) -> (ranged: URL, base: URL?)? {
        guard range.lowerBound >= 0, range.upperBound != .max, !range.isEmpty,
              isGooglevideoHTTPS(url),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        let query = parts.percentEncodedQuery ?? ""
        let kept = stripRangeFields(from: query)
        let base: URL?
        if keepBase {
            if kept == query {
                base = url
            } else {
                parts.percentEncodedQuery = kept.isEmpty ? nil : kept
                base = parts.url ?? url
            }
        } else {
            base = nil
        }
        parts.percentEncodedQuery = (kept.isEmpty ? "" : kept + "&") + "range=\(range.lowerBound)-\(range.upperBound - 1)"
        guard let ranged = parts.url else { return nil }
        return (ranged, base)
    }

    /// Drops `range` query items while preserving signed percent encoding, for caching a redirected base URL
    static func strippingRangeQuery(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        guard let query = parts.percentEncodedQuery else { return url }
        let kept = stripRangeFields(from: query)
        if kept == query { return url }
        parts.percentEncodedQuery = kept.isEmpty ? nil : kept
        return parts.url
    }

    /// Most signed addresses have dozens of fields and no range, scan in place so that path allocates nothing
    private static func stripRangeFields(from query: String) -> String {
        guard !query.isEmpty else { return query }
        let utf8 = query.utf8
        var result: String?
        var hasKept = false
        var start = utf8.startIndex
        while true {
            let amp = utf8[start...].firstIndex(of: UInt8(ascii: "&"))
            let end = amp ?? utf8.endIndex
            let eq = utf8[start..<end].firstIndex(of: UInt8(ascii: "=")) ?? end
            let key = utf8[start..<eq]
            let drop = key.elementsEqual("range".utf8)
                || (key.contains(UInt8(ascii: "%")) && String(decoding: key, as: UTF8.self).removingPercentEncoding == "range")
            if drop {
                if result == nil {
                    result = start > utf8.startIndex ? String(query[..<utf8.index(before: start)]) : ""
                }
            } else {
                if result != nil {
                    if hasKept { result?.append("&") }
                    result?.append(contentsOf: query[start..<end])
                }
                hasKept = true
            }
            guard let amp else { break }
            start = utf8.index(after: amp)
        }
        return result ?? query
    }

    /// Only HTTPS googlevideo hosts get query ranges and HTTP/3 hints
    static func isGooglevideoHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host().map(domain) == "googlevideo.com"
    }

    /// The host's last two labels, which a redirect may not leave
    static func domain(of host: String) -> String {
        var labelEnd = host.endIndex
        var last: Range<String.Index>?
        var prev: Range<String.Index>?
        var index = host.endIndex
        while index > host.startIndex {
            let before = host.index(before: index)
            if host[before] == "." {
                if index < labelEnd {
                    if last == nil {
                        last = index..<labelEnd
                    } else {
                        prev = index..<labelEnd
                        break
                    }
                }
                labelEnd = before
            }
            index = before
        }
        if prev == nil, host.startIndex < labelEnd {
            if last == nil {
                last = host.startIndex..<labelEnd
            } else {
                prev = host.startIndex..<labelEnd
            }
        }
        guard let last else { return "" }
        guard let prev else { return host[last].lowercased() }
        if host.index(after: prev.upperBound) == last.lowerBound {
            return host[prev.lowerBound..<last.upperBound].lowercased()
        }
        return "\(host[prev].lowercased()).\(host[last].lowercased())"
    }
}

/// Refuses statuses the download cannot use and redirects to another domain.
final class RangeDelegate: NSObject, URLSessionDataDelegate, Sendable {
    /// Bytes passed straight through before coalescing small TLS/QUIC chunks to cut audio-queue wakeups
    static let coalesceThreshold = 65_536

    private struct State: Sendable {
        var remaining: Int64?
        var delivered: Int64 = 0
        var buffer = Data()
        var cancelled = false

        mutating func drain() -> Data? {
            guard !buffer.isEmpty else { return nil }
            let ready = buffer
            buffer = Data()
            delivered += Int64(ready.count)
            return ready
        }
    }

    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private let queryRanged: Bool
    private let range: Range<Int64>
    private let domain: String?
    private let onRedirect: (@Sendable (URL) -> Void)?
    private let state = Mutex(State())

    init(
        continuation: AsyncThrowingStream<Data, any Error>.Continuation,
        queryRanged: Bool,
        range: Range<Int64>,
        domain: String?,
        onRedirect: (@Sendable (URL) -> Void)? = nil
    ) {
        self.continuation = continuation
        self.queryRanged = queryRanged
        self.range = range
        self.domain = domain
        self.onRedirect = onRedirect
    }

    /// Query-ranged googlevideo answers send HTTP 200 for the slice alone, so reject a full-file body
    static func responseError(
        status: Int,
        range: Range<Int64>,
        queryRanged: Bool,
        expectedContentLength: Int64 = -1,
        contentRange: String? = nil
    ) -> ByteSourceError? {
        switch status {
        case 206:
            if let contentRange, !matches(contentRange, start: range.lowerBound, length: expectedContentLength) {
                return .notPartial
            }
            return nil
        case 200:
            guard range.lowerBound > 0 else { return nil }
            if !queryRanged || expectedContentLength > range.upperBound - range.lowerBound { return .notPartial }
            return nil
        case 403:
            return .refused
        default:
            return .status(status)
        }
    }

    /// A proxy can return a different slice with the right byte count
    private static func matches(_ header: String, start: Int64, length: Int64) -> Bool {
        let fields = header.split(separator: " ")
        guard fields.count == 2, fields[0].caseInsensitiveCompare("bytes") == .orderedSame else { return false }
        let span = fields[1].split(separator: "/", omittingEmptySubsequences: false)
        guard span.count == 2 else { return false }
        let bounds = span[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, Int64(bounds[0]) == start, let last = Int64(bounds[1]), last >= start,
              length < 0 || last - start == length - 1 else { return false }
        return span[1] == "*" || Int64(span[1]).map { $0 > last } == true
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard let error = Self.responseError(
            status: status,
            range: range,
            queryRanged: queryRanged,
            expectedContentLength: response.expectedContentLength,
            contentRange: status == 206 ? http?.value(forHTTPHeaderField: "Content-Range") : nil
        ) else {
            // A server can ignore the warm-up range and start sending the whole song
            if range.upperBound != .max {
                let limit = range.upperBound - range.lowerBound
                if response.expectedContentLength < 0 || response.expectedContentLength > limit {
                    state.withLock { $0.remaining = limit }
                }
            }
            completionHandler(.allow)
            return
        }
        continuation.finish(throwing: error)
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (emit, done) = state.withLock { state -> (Data?, Bool) in
            guard !state.cancelled else { return (nil, false) }
            let count: Int
            let done: Bool
            if let bytes = state.remaining {
                let take = min(bytes, Int64(data.count))
                state.remaining = bytes - take
                count = Int(take)
                done = take == bytes
            } else {
                count = data.count
                done = false
            }
            guard count > 0 else {
                return (done ? state.drain() : nil, done)
            }
            let piece = count == data.count ? data : data.prefix(count)
            // Pass chunks straight through while cold so time to first sound stays untouched
            if state.delivered < Int64(Self.coalesceThreshold) {
                state.delivered += Int64(piece.count)
                return (piece, done)
            }
            if state.buffer.isEmpty, piece.count >= Self.coalesceThreshold || done {
                state.delivered += Int64(piece.count)
                return (piece, done)
            }
            if state.buffer.isEmpty {
                state.buffer.reserveCapacity(Self.coalesceThreshold)
            }
            state.buffer.append(piece)
            if state.buffer.count >= Self.coalesceThreshold || done {
                return (state.drain(), done)
            }
            return (nil, false)
        }
        if let emit {
            continuation.yield(emit)
        }
        // Finishing cancels the task even while the playback engine is busy with another track
        if done { continuation.finish() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let tail = flush() {
            continuation.yield(tail)
        }
        continuation.finish(throwing: error)
    }

    func cancel() {
        state.withLock { state in
            state.cancelled = true
            state.buffer = Data()
        }
    }

    private func flush() -> Data? {
        state.withLock { state in
            guard !state.cancelled else { return nil }
            return state.drain()
        }
    }

    /// Keep redirects on the same domain and restore the exact slice, even if the server changed it
    func redirectedRequest(for request: URLRequest) -> URLRequest? {
        // YTMCore's `HostAllowlist.isHost`, copied, as YTMAudio depends on no other module
        guard let url = request.url, url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host()?.lowercased(), let domain,
              !host.hasPrefix("."), host == domain || host.hasSuffix("." + domain) else { return nil }
        var next = request
        let base: URL?
        if queryRanged {
            guard let (ranged, stripped) = HTTPByteSource.rangedRedirect(url, range: range, keepBase: onRedirect != nil) else { return nil }
            next.url = ranged
            next.setValue(nil, forHTTPHeaderField: "Range")
            next.assumesHTTP3Capable = true
            base = stripped
        } else {
            next.setValue(HTTPByteSource.rangeHeader(range), forHTTPHeaderField: "Range")
            let googlevideo = HTTPByteSource.isGooglevideoHTTPS(url)
            next.assumesHTTP3Capable = googlevideo
            base = onRedirect == nil ? nil : (googlevideo ? (HTTPByteSource.strippingRangeQuery(url) ?? url) : url)
        }
        if let onRedirect, let base {
            onRedirect(base)
        }
        return next
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(redirectedRequest(for: request))
    }
}
