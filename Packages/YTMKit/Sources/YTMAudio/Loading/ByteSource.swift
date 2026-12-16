import Foundation
import Synchronization

protocol ByteSource: Sendable {
    /// An upper bound of `Int64.max` asks for the rest of a file of unknown length.
    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error>
}

enum ByteSourceError: Error, Equatable {
    /// The server refused the URL itself, so asking again cannot help, but a fresh URL may.
    case refused
    case status(Int)
    /// The answer starts at the file's first byte, which must not follow the bytes already held.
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

    /// The audio cache keeps the files, so nothing is cached or remembered here.
    private var session: URLSession {
        made.withLock { made in
            if let made { return made }
            let configuration = URLSessionConfiguration.default
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpCookieStorage = nil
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
        let (request, queryRanged) = Self.request(for: url, headers: headers, range: range)
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        let task = session.dataTask(with: request)
        task.delegate = RangeDelegate(
            continuation: continuation,
            partial: range.lowerBound > 0,
            queryRanged: queryRanged,
            range: range,
            expectedLength: queryRanged ? range.upperBound - range.lowerBound : nil,
            domain: url.host().map(Self.domain)
        )
        continuation.onTermination = { _ in task.cancel() }
        task.resume()
        return stream
    }

    /// Bounded googlevideo ranges go in the query instead of a Range header, saving a few ms on cold streams
    static func request(for url: URL, headers: [String: String], range: Range<Int64>) -> (request: URLRequest, queryRanged: Bool) {
        let googlevideo = isGooglevideoHTTPS(url)
        let ranged = googlevideo ? queryRangedURL(url, range: range) : nil
        let target = ranged ?? url
        var request = URLRequest(url: target)
        request.assumesHTTP3Capable = googlevideo
        for (name, value) in headers {
            if ranged != nil, name.caseInsensitiveCompare("Range") == .orderedSame { continue }
            request.setValue(value, forHTTPHeaderField: name)
        }
        if ranged == nil {
            let last = range.upperBound == .max ? "" : String(range.upperBound - 1)
            request.setValue("bytes=\(range.lowerBound)-\(last)", forHTTPHeaderField: "Range")
        }
        return (request, ranged != nil)
    }

    /// Preserves the percent encoding of every other query item so signed googlevideo URLs stay valid
    static func queryRangedURL(_ url: URL, range: Range<Int64>) -> URL? {
        guard range.lowerBound >= 0, range.upperBound != .max, !range.isEmpty,
              isGooglevideoHTTPS(url),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        var items = parts.percentEncodedQueryItems ?? []
        items.removeAll { $0.name == "range" }
        items.append(URLQueryItem(name: "range", value: "\(range.lowerBound)-\(range.upperBound - 1)"))
        parts.percentEncodedQueryItems = items
        return parts.url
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
    let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    let partial: Bool
    let queryRanged: Bool
    let range: Range<Int64>
    let expectedLength: Int64?
    let domain: String?
    private let remaining = Mutex<Int64?>(nil)

    init(
        continuation: AsyncThrowingStream<Data, any Error>.Continuation,
        partial: Bool,
        queryRanged: Bool,
        range: Range<Int64>,
        expectedLength: Int64?,
        domain: String?
    ) {
        self.continuation = continuation
        self.partial = partial
        self.queryRanged = queryRanged
        self.range = range
        self.expectedLength = expectedLength
        self.domain = domain
    }

    /// Query-ranged googlevideo answers send HTTP 200 for the slice alone, so reject a full-file body
    static func responseError(
        status: Int,
        partial: Bool,
        queryRanged: Bool,
        expectedContentLength: Int64 = -1,
        expectedLength: Int64? = nil
    ) -> ByteSourceError? {
        switch status {
        case 206:
            return nil
        case 200:
            guard partial else { return nil }
            if !queryRanged { return .notPartial }
            if let expectedLength, expectedContentLength > expectedLength { return .notPartial }
            return nil
        case 403:
            return .refused
        default:
            return .status(status)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let error = Self.responseError(
            status: status,
            partial: partial,
            queryRanged: queryRanged,
            expectedContentLength: response.expectedContentLength,
            expectedLength: expectedLength
        ) else {
            // A server can ignore the warm-up range and start sending the whole song
            if range.upperBound != .max {
                let limit = range.upperBound - range.lowerBound
                if response.expectedContentLength < 0 || response.expectedContentLength > limit {
                    remaining.withLock { $0 = limit }
                }
            }
            completionHandler(.allow)
            return
        }
        continuation.finish(throwing: error)
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (count, done) = remaining.withLock { left -> (Int, Bool) in
            guard let bytes = left else { return (data.count, false) }
            let take = min(bytes, Int64(data.count))
            left = bytes - take
            return (Int(take), take == bytes)
        }
        if count > 0 {
            let piece = count == data.count ? data : data.subdata(in: data.startIndex..<(data.startIndex + count))
            continuation.yield(piece)
        }
        // Finishing cancels the task even while the playback engine is busy with another track
        if done { continuation.finish() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        continuation.finish(throwing: error)
    }

    /// Keeps redirects on the same domain and puts the query range back if the server dropped it
    func redirectedRequest(for request: URLRequest) -> URLRequest? {
        // YTMCore's `HostAllowlist.isHost`, copied, as YTMAudio depends on no other module
        guard let url = request.url, url.scheme?.lowercased() == "https", let host = url.host()?.lowercased(), let domain,
              host == domain || host.hasSuffix("." + domain) else { return nil }
        var next = request
        if queryRanged {
            let hasRange = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .percentEncodedQueryItems?.contains { $0.name == "range" && !($0.value ?? "").isEmpty } == true
            if !hasRange {
                guard let ranged = HTTPByteSource.queryRangedURL(url, range: range) else { return nil }
                next.url = ranged
            }
            next.setValue(nil, forHTTPHeaderField: "Range")
        }
        next.assumesHTTP3Capable = HTTPByteSource.isGooglevideoHTTPS(next.url ?? url)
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
