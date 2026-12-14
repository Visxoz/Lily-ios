import Foundation
import Synchronization

/// Every URL taken from a response, and every redirect, is checked with `isAllowed`, so a hostile or broken response
/// can never send the app elsewhere.
package enum HTTP {
    /// Allowed with their subdomains.
    private static let domains = [
        "youtube.com",
        "googlevideo.com",
        "ytimg.com",
        "googleusercontent.com",
        "ggpht.com",
        // Built-in artwork, such as Liked music's.
        "gstatic.com",
    ]
    /// Exact hosts only, scrobblers, Discord, Apple Music, Spotify, Deezer, Tidal, the lyrics sites and GitHub's API
    private static let hosts: Set<String> = [
        "ws.audioscrobbler.com", "www.last.fm", "api.listenbrainz.org", "api.github.com",
        "discord.com", "cdn.discordapp.com",
        "music.apple.com", "amp-api.music.apple.com", "mvod.itunes.apple.com",
        "is1-ssl.mzstatic.com", "is2-ssl.mzstatic.com", "is3-ssl.mzstatic.com", "is4-ssl.mzstatic.com", "is5-ssl.mzstatic.com",
        "open.spotify.com", "open.spotifycdn.com", "api-partner.spotify.com", "spclient.wg.spotify.com", "canvaz.scdn.co",
        "api.deezer.com", "api.tidal.com", "resources.tidal.com",
        "lrc.red", "lrclib.net", "mobileservice.kugou.com", "krcs.kugou.com", "lyrics.api.dacubeking.com", "music.163.com",
        // SponsorBlock's parts to skip
        "sponsor.ajay.app",
    ]
    /// Fetched only by callers naming it, never from a response
    static let githubFiles = "raw.githubusercontent.com"

    private static let rfc7231: Date.FormatString =
        "\(weekday: .abbreviated), \(day: .twoDigits) \(month: .abbreviated) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) GMT"

    /// As the `Date` and `Retry-After` headers send them
    static let date = Date.ParseStrategy(
        format: rfc7231, locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt
    )

    /// Formats a timestamp as an RFC 7231 HTTP-date header
    package static let httpDateFormat = Date.VerbatimFormatStyle(
        format: rfc7231, locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt, calendar: Calendar(identifier: .gregorian)
    )

    /// Parses a `Retry-After` header in seconds or RFC 7231 date form, nil when missing or unreadable
    static func retryAfterSeconds(in response: HTTPURLResponse, now: Date = .now) -> Double? {
        guard let header = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = Double(trimmed), seconds.isFinite {
            return seconds
        }
        if let parsed = try? Date(trimmed, strategy: date) {
            return parsed.timeIntervalSince(now)
        }
        return nil
    }

    private static let httpsScheme = Array("https".utf8)
    private static let wssScheme = Array("wss".utf8)
    private static let hexDigits = Array("0123456789ABCDEF".utf8)

    private static func matchesASCII(_ text: String, lowercase expected: [UInt8]) -> Bool {
        let utf8 = text.utf8
        guard utf8.count == expected.count else { return false }
        var i = utf8.startIndex
        for target in expected {
            var byte = utf8[i]
            if byte >= 65, byte <= 90 { byte |= 0x20 }
            guard byte == target else { return false }
            utf8.formIndex(after: &i)
        }
        return true
    }

    /// `extra` is one more exact host, for this request alone
    static func isAllowed(_ url: URL, allowing extra: String? = nil) -> Bool {
        guard let scheme = url.scheme, matchesASCII(scheme, lowercase: httpsScheme),
              let rawHost = url.host(), !rawHost.isEmpty
        else {
            return false
        }
        if domains.contains(where: { HostAllowlist.isHost(rawHost, within: $0) }) { return true }
        let host = rawHost.utf8.allSatisfy({ $0 < 0x80 && !($0 >= 65 && $0 <= 90) }) ? rawHost : rawHost.lowercased()
        return host == extra || hosts.contains(host)
    }

    /// WebSocket connections go only to Discord's gateway over TLS on the standard port
    static func isAllowedSocket(_ url: URL) -> Bool {
        guard let scheme = url.scheme, matchesASCII(scheme, lowercase: wssScheme),
              url.user == nil,
              url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host(),
              !host.isEmpty
        else { return false }
        return HostAllowlist.isHost(host, within: "discord.gg")
    }

    /// youtube.com or a subdomain: the only hosts sent or let set the account's cookies.
    static func isYouTube(_ host: String?) -> Bool {
        host.map { HostAllowlist.isHost($0, within: "youtube.com") } ?? false
    }

    /// `request` if a redirect to it may be followed, else nil
    static func allowedRedirect(_ request: URLRequest) -> URLRequest? {
        request.url.map { isAllowed($0) } == true ? request : nil
    }

    /// Nothing is cached and no cookie is kept: the signed-in Cookie header is set per request from the Keychain.
    static let api: URLSession = {
        let config = uncached()
        // A request that has not answered in 15 s is not going to.
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        return session(config)
    }()

    /// Moving art's clips and its players' scripts, some of several MB, and uploads, so only silence ends a request, never a slow link.
    static let clips: URLSession = {
        let config = uncached()
        config.timeoutIntervalForRequest = 20
        return session(config)
    }()

    /// Long-lived WebSockets stay silent between heartbeats, so idle timeout sits well above Discord's cycle and never redirects
    static let socket: URLSession = {
        let config = uncached()
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 0
        return session(config, delegate: NoRedirects.shared)
    }()

    private static func uncached() -> URLSessionConfiguration {
        // Default keeps TLS session tickets and Alt-Svc across launches while caching no bodies or cookies
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    /// Every session keeps no cookies, goes through the user's proxy and checks its redirects.
    private static func session(
        _ config: URLSessionConfiguration, delegate: any URLSessionTaskDelegate = RedirectGuard.shared
    ) -> URLSession {
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        Proxy.apply(to: config)
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    /// Artwork, cached on disk across launches, within Lily for Windows's budget. Kept here, as a session's
    /// `configuration` is a copy. Little in memory, as the image cache already holds the art decoded.
    static let artworkCache = URLCache(
        memoryCapacity: 1 << 20,
        diskCapacity: 128 << 20,
        directory: URL.cachesDirectory.appending(path: "artwork", directoryHint: .isDirectory)
    )

    static let media: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = artworkCache
        // Artwork URLs name their image and size, so a stored copy is right for a long while; revalidating after the
        // short max-age only delays the image. `ImagePipeline` revalidates one older than 90 days.
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 20
        return session(config)
    }()

    /// Checks the host and fails outside 2xx; errors omit the URL, which may carry stream signatures. `retries`
    /// re-asks a 5xx, 429, stray 403 or timeout. `refusals` pauses and counts each attempt, `sign` sets its headers
    /// once its turn comes, and `answered` sees every answer.
    static func data(
        for request: URLRequest, session: URLSession = api, retries: Int = 0, refusals: Refusals? = nil,
        retryDelay: (Int) -> Duration = HTTP.retryDelay(after:),
        sign: (inout URLRequest) async -> Void = { _ in },
        answered: (HTTPURLResponse) async -> Void = { _ in }
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, isAllowed(url) else { throw YTMError.blocked }
        var attempt = 0
        while true {
            let paused = await refusals?.waitForTurn() ?? false
            var signed = request
            await sign(&signed)
            do {
                let (data, response) = try await session.data(for: signed)
                guard let http = response as? HTTPURLResponse else { throw YTMError.unreadable }
                await answered(http)
                let refused = isStrayRefusal(status: http.statusCode, body: data)
                refusals?.answered(refused: refused)
                if (200..<300).contains(http.statusCode) { return (data, http) }
                // Refused even after a pause: failing beats holding the caller through another.
                guard attempt < retries, refused || isTransient(status: http.statusCode), !(paused && refused) else {
                    throw YTMError(status: http.statusCode)
                }
            } catch let error as URLError {
                guard attempt < retries, error.code == .timedOut else { throw surfaced(error) }
            }
            try await Task.sleep(for: retryDelay(attempt))
            attempt += 1
        }
    }

    /// Result of a conditional GET, either a fresh body or an unchanged 304
    enum ConditionalData: Sendable {
        case modified(Data, HTTPURLResponse)
        case notModified(HTTPURLResponse)
    }

    /// Checks the host and sends `If-None-Match` when given a valid ETag, failing with 413 past `limit`
    static func conditionalData(
        for request: URLRequest, etag: String?, session: URLSession = api,
        delegate: (any URLSessionTaskDelegate)? = nil, allowing extra: String? = nil, limit: Int? = nil
    ) async throws -> ConditionalData {
        guard let url = request.url, isAllowed(url, allowing: extra) else { throw YTMError.blocked }
        var request = request
        if let etag, ETagStore.isValid(etag) {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        do {
            guard let limit else {
                let (data, response) = try await session.data(for: request, delegate: delegate)
                return try await conditional(response) { data }
            }
            if delegate == nil || delegate is NoRedirects {
                let outcome = try await boundedData(
                    for: request, session: session, limit: limit,
                    allowsNotModified: true, allowRedirects: !(delegate is NoRedirects), allowing: extra
                )
                switch outcome {
                case .modified(let data, let http): return .modified(data, http)
                case .notModified(let http): return .notModified(http)
                case .tooLarge: throw YTMError(status: 413)
                }
            }
            let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
            do {
                // A 304 is left to end by itself, keeping the connection alive
                return try await conditional(response) {
                    guard let data = try await whole(bytes, limit: limit) else { throw YTMError(status: 413) }
                    return data
                }
            } catch {
                bytes.task.cancel()
                throw error
            }
        } catch let error as URLError {
            throw surfaced(error)
        }
    }

    /// `body` read only for a 2xx, failing on any status but 304
    private static func conditional(
        _ response: URLResponse, body: () async throws -> Data
    ) async throws -> ConditionalData {
        guard let http = response as? HTTPURLResponse else { throw YTMError.unreadable }
        if http.statusCode == 304 { return .notModified(http) }
        guard (200..<300).contains(http.statusCode) else { throw YTMError(status: http.statusCode) }
        let data = try await body()
        return .modified(data, http)
    }

    /// Not retried, `allowing` admits one more host but not its redirects
    static func bytes(
        for request: URLRequest, session: URLSession = api, allowing extra: String? = nil,
        answered: (HTTPURLResponse) -> Void = { _ in }
    ) async throws -> URLSession.AsyncBytes {
        guard let url = request.url, isAllowed(url, allowing: extra) else { throw YTMError.blocked }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            let http = response as? HTTPURLResponse
            if let http { answered(http) }
            let status = http?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                bytes.task.cancel()
                throw YTMError(status: status)
            }
            return bytes
        } catch let error as URLError {
            throw surfaced(error)
        }
    }

    /// Streams response chunks directly after validating status
    package static func chunks(
        for request: URLRequest, session: URLSession = api,
        answered: @escaping @Sendable (HTTPURLResponse) -> Void = { _ in }
    ) async throws -> AsyncThrowingStream<Data, any Error> {
        guard let url = request.url, isAllowed(url) else { throw YTMError.blocked }
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        let task = session.dataTask(with: request)
        let delegate = ChunkStreamDelegate(stream: continuation, answered: answered)
        task.delegate = delegate
        continuation.onTermination = { termination in
            if case .cancelled = termination { task.cancel() }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Void, any Error>) in
                if delegate.start(waiting) {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            delegate.cancel()
            task.cancel()
        }
        if Task.isCancelled {
            task.cancel()
            throw CancellationError()
        }
        return stream
    }

    /// `bytes` whole or nil past `limit`, a failed read surfaced like a failed request
    static func body<Bytes: AsyncSequence>(of bytes: Bytes, limit: Int) async throws -> Data? where Bytes.Element == UInt8 {
        // Appends far faster than `Data`
        var body: [UInt8] = []
        body.reserveCapacity(min(limit, 64 << 10))
        do {
            for try await byte in bytes {
                guard body.count < limit else { return nil }
                body.append(byte)
            }
        } catch let error as URLError {
            throw surfaced(error)
        }
        return Data(body)
    }

    /// Nil past `limit`, `extra` admitting one more host
    static func body(
        of request: URLRequest, session: URLSession = api, allowing extra: String? = nil, limit: Int
    ) async throws -> Data? {
        guard let url = request.url, isAllowed(url, allowing: extra) else { throw YTMError.blocked }
        switch try await boundedData(for: request, session: session, limit: limit, allowsNotModified: false, allowRedirects: true, allowing: extra) {
        case .modified(let data, _): return data
        case .notModified: throw YTMError.unreadable
        case .tooLarge: return nil
        }
    }

    /// Reads response chunks on a task delegate up to `limit`, avoiding byte-by-byte async iteration
    private static func boundedData(
        for request: URLRequest, session: URLSession, limit: Int,
        allowsNotModified: Bool, allowRedirects: Bool, allowing extra: String?
    ) async throws -> BoundedDataDelegate.Outcome {
        let task = session.dataTask(with: request)
        let delegate = BoundedDataDelegate(limit: limit, allowsNotModified: allowsNotModified, allowRedirects: allowRedirects, extraHost: extra)
        task.delegate = delegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting in
                if delegate.start(waiting) {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            delegate.cancel()
            task.cancel()
        }
    }

    /// `body(of:limit:)`, its download ended unless read to the end
    private static func whole(_ stream: URLSession.AsyncBytes, limit: Int) async throws -> Data? {
        var finished = false
        defer { if !finished { stream.task.cancel() } }
        let data = try await body(of: stream, limit: limit)
        finished = data != nil
        return data
    }

    /// To a temporary file the caller moves, so a large body never sits in memory; checked as `data` is, without retries.
    static func download(_ request: URLRequest, session: URLSession, answered: (HTTPURLResponse) -> Void) async throws -> URL {
        guard let url = request.url, isAllowed(url) else { throw YTMError.blocked }
        do {
            let (file, response) = try await session.download(for: request)
            let http = response as? HTTPURLResponse
            if let http { answered(http) }
            let status = http?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                try? FileManager.default.removeItem(at: file)
                throw YTMError(status: status)
            }
            return file
        } catch let error as URLError {
            throw surfaced(error)
        }
    }

    /// Streamed from `file`, checked as `download` is, `progress` told each whole percent sent
    static func upload(
        _ request: URLRequest, fromFile file: URL, session: URLSession, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard let url = request.url, isAllowed(url) else { throw YTMError.blocked }
        do {
            let (_, response) = try await session.upload(for: request, fromFile: file, delegate: UploadDelegate(progress))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { throw YTMError(status: status) }
        } catch let error as URLError {
            throw surfaced(error)
        }
    }

    /// To the host asked only, any status returned and every failure a `URLError` for the caller to word
    static func unredirected(_ request: URLRequest, session: URLSession = api) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request, delegate: NoRedirects.shared)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    /// Failures worded without their URL
    static func surfaced(_ error: URLError) -> any Error {
        error.code == .cancelled ? CancellationError() : YTMError(error)
    }

    static func isTransient(status: Int) -> Bool {
        status == 429 || (500..<600).contains(status)
    }

    /// A 403 not for want of permission, as to someone else's private playlist: YouTube refuses a share of requests
    /// so, at random and in runs, and answers the same request moments later.
    static func isStrayRefusal(status: Int, body: Data) -> Bool {
        guard status == 403 else { return false }
        let message = (try? JSON(data: body))?["error", "message"].string ?? ""
        return !message.lowercased().contains("permission")
    }

    /// 3^n seconds, jittered so callers refused together don't retry together.
    static func retryDelay(after attempt: Int) -> Duration {
        let milliseconds = pow(3, Double(attempt)) * Double.random(in: 800..<1500)
        return .milliseconds(Int(min(max(milliseconds, 1000), 60_000)))
    }

    /// Encodes form fields, escaping `*` too so both WHATWG and RFC 3986 accept it
    static func formEncoded(_ params: [(name: String, value: String)]) -> Data {
        var body: [UInt8] = []
        body.reserveCapacity(params.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count + 2 })
        for (index, (name, value)) in params.enumerated() {
            if index > 0 { body.append(UInt8(ascii: "&")) }
            escapeForm(name, into: &body)
            body.append(UInt8(ascii: "="))
            escapeForm(value, into: &body)
        }
        return Data(body)
    }

    private static func escapeForm(_ string: String, into body: inout [UInt8]) {
        for byte in string.utf8 {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"):
                body.append(byte)
            case UInt8(ascii: " "):
                body.append(UInt8(ascii: "+"))
            default:
                body.append(UInt8(ascii: "%"))
                body.append(hexDigits[Int(byte >> 4)])
                body.append(hexDigits[Int(byte & 0xF)])
            }
        }
    }
}

/// The audio engine can't import YTMCore, so the player checks each stream URL, refreshed ones too, here.
public enum HostAllowlist {
    public static func allows(_ url: URL) -> Bool { HTTP.isAllowed(url) }

    /// `host` is `domain` or one of its subdomains, whatever the case of either.
    public static func isHost(_ host: some StringProtocol, within domain: String) -> Bool {
        let hostUTF8 = host.utf8
        let domainUTF8 = domain.utf8
        let hostCount = hostUTF8.count
        let domainCount = domainUTF8.count
        func fallback() -> Bool {
            let (hLower, dLower) = (host.lowercased(), domain.lowercased())
            return hLower == dLower || hLower.hasSuffix("." + dLower)
        }
        guard hostCount >= domainCount else {
            return (hostUTF8.contains(where: { $0 >= 0x80 }) || domainUTF8.contains(where: { $0 >= 0x80 })) ? fallback() : false
        }
        let offset = hostCount - domainCount
        var hostIndex = hostUTF8.startIndex
        if offset > 0 {
            let dotIndex = hostUTF8.index(hostIndex, offsetBy: offset - 1)
            guard hostUTF8[dotIndex] == UInt8(ascii: ".") else {
                return (hostUTF8.contains(where: { $0 >= 0x80 }) || domainUTF8.contains(where: { $0 >= 0x80 })) ? fallback() : false
            }
            hostIndex = hostUTF8.index(after: dotIndex)
        }
        var domainIndex = domainUTF8.startIndex
        while domainIndex < domainUTF8.endIndex {
            var h = hostUTF8[hostIndex]
            var d = domainUTF8[domainIndex]
            // Non-ASCII hosts fall back to Unicode lowercasing
            if h >= 0x80 || d >= 0x80 { return fallback() }
            if h >= 65, h <= 90 { h |= 0x20 }
            if d >= 65, d <= 90 { d |= 0x20 }
            guard h == d else { return false }
            hostUTF8.formIndex(after: &hostIndex)
            domainUTF8.formIndex(after: &domainIndex)
        }
        return true
    }
}

/// Accumulates response chunks up to `limit`, failing fast when `Content-Length` or received bytes exceed it
private final class BoundedDataDelegate: NSObject, URLSessionDataDelegate, Sendable {
    enum Outcome: Sendable {
        case modified(Data, HTTPURLResponse)
        case notModified(HTTPURLResponse)
        case tooLarge
    }

    private struct State {
        var continuation: CheckedContinuation<Outcome, any Error>?
        var response: HTTPURLResponse?
        var body = Data()
        var settled = false
    }

    private let state = Mutex(State())
    private let limit: Int
    private let allowsNotModified: Bool
    private let allowRedirects: Bool
    private let extraHost: String?

    init(limit: Int, allowsNotModified: Bool, allowRedirects: Bool, extraHost: String?) {
        self.limit = limit
        self.allowsNotModified = allowsNotModified
        self.allowRedirects = allowRedirects
        self.extraHost = extraHost
    }

    func start(_ continuation: CheckedContinuation<Outcome, any Error>) -> Bool {
        let alreadySettled = state.withLock { state -> Bool in
            guard !state.settled else { return true }
            state.continuation = continuation
            return false
        }
        if alreadySettled { continuation.resume(throwing: CancellationError()) }
        return alreadySettled
    }

    func cancel() {
        let waiting = state.withLock { state -> CheckedContinuation<Outcome, any Error>? in
            guard !state.settled else { return nil }
            state.settled = true
            state.body = Data()
            let waiting = state.continuation
            state.continuation = nil
            return waiting
        }
        waiting?.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(allowRedirects ? HTTP.allowedRedirect(request) : nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let url = response.url, !HTTP.isAllowed(url, allowing: extraHost) {
            finish(.failure(YTMError.blocked))
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            finish(.failure(YTMError.unreadable))
            completionHandler(.cancel)
            return
        }
        if allowsNotModified, http.statusCode == 304 {
            finish(.success(.notModified(http)))
            // Leave the empty 304 to finish naturally so the connection stays alive
            completionHandler(.allow)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            finish(.failure(YTMError(status: http.statusCode)))
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > Int64(limit) {
            finish(.success(.tooLarge))
            completionHandler(.cancel)
            return
        }
        let active = state.withLock { state -> Bool in
            guard !state.settled else { return false }
            state.response = http
            if response.expectedContentLength > 0 {
                state.body.reserveCapacity(min(Int(response.expectedContentLength), limit))
            }
            return true
        }
        completionHandler(active ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overflow: CheckedContinuation<Outcome, any Error>? = state.withLock { state in
            guard !state.settled else { return nil }
            if data.count > limit - state.body.count {
                state.settled = true
                state.body = Data()
                let waiting = state.continuation
                state.continuation = nil
                return waiting
            }
            state.body.append(data)
            return nil
        }
        if let overflow {
            dataTask.cancel()
            overflow.resume(returning: .tooLarge)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let mapped: (any Error)? = error.map { ($0 as? URLError).map(HTTP.surfaced) ?? $0 }
        let settled = state.withLock { state -> (CheckedContinuation<Outcome, any Error>?, HTTPURLResponse?, Data) in
            guard !state.settled else { return (nil, nil, Data()) }
            state.settled = true
            let waiting = state.continuation
            let response = state.response
            let body = state.body
            state.continuation = nil
            state.body = Data()
            return (waiting, response, body)
        }
        guard let waiting = settled.0 else { return }
        if let mapped {
            waiting.resume(throwing: mapped)
        } else if let response = settled.1 {
            waiting.resume(returning: .modified(settled.2, response))
        } else {
            waiting.resume(throwing: YTMError.unreadable)
        }
    }

    private func finish(_ result: Result<Outcome, any Error>) {
        let waiting = state.withLock { state -> CheckedContinuation<Outcome, any Error>? in
            guard !state.settled else { return nil }
            state.settled = true
            state.body = Data()
            let waiting = state.continuation
            state.continuation = nil
            return waiting
        }
        waiting?.resume(with: result)
    }
}

/// Passes response chunks directly on a task delegate so callers avoid byte-by-byte reads without making a new session
private final class ChunkStreamDelegate: NSObject, URLSessionDataDelegate, Sendable {
    private enum State {
        case initial
        case cancelledBeforeStart
        case waiting(CheckedContinuation<Void, any Error>)
        case streaming
        case ended
    }

    private let state = Mutex<State>(.initial)
    private let stream: AsyncThrowingStream<Data, any Error>.Continuation
    private let answered: @Sendable (HTTPURLResponse) -> Void

    init(stream: AsyncThrowingStream<Data, any Error>.Continuation, answered: @escaping @Sendable (HTTPURLResponse) -> Void) {
        self.stream = stream
        self.answered = answered
    }

    /// Registers the header continuation, returning true if cancellation arrived first
    func start(_ continuation: CheckedContinuation<Void, any Error>) -> Bool {
        let cancelled = state.withLock { state -> Bool in
            switch state {
            case .initial:
                state = .waiting(continuation)
                return false
            case .cancelledBeforeStart, .waiting, .streaming, .ended:
                state = .ended
                return true
            }
        }
        if cancelled {
            continuation.resume(throwing: CancellationError())
            stream.finish(throwing: CancellationError())
        }
        return cancelled
    }

    func cancel() {
        let waiting = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            switch state {
            case .initial:
                state = .cancelledBeforeStart
                return nil
            case .waiting(let continuation):
                state = .ended
                return continuation
            case .cancelledBeforeStart, .streaming, .ended:
                return nil
            }
        }
        if let waiting {
            waiting.resume(throwing: CancellationError())
            stream.finish(throwing: CancellationError())
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(HTTP.allowedRedirect(request))
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let url = response.url, !HTTP.isAllowed(url) {
            failWaiting(YTMError.blocked)
            completionHandler(.cancel)
            return
        }
        let http = response as? HTTPURLResponse
        if let http { answered(http) }
        let status = http?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            failWaiting(YTMError(status: status))
            completionHandler(.cancel)
            return
        }
        let waiting = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard case .waiting(let continuation) = state else { return nil }
            state = .streaming
            return continuation
        }
        guard let waiting else {
            completionHandler(.cancel)
            return
        }
        waiting.resume()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let active = state.withLock { state in
            if case .streaming = state { true } else { false }
        }
        if active, !data.isEmpty { stream.yield(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let mapped: (any Error)? = error.map { ($0 as? URLError).map(HTTP.surfaced) ?? $0 }
        let outcome = state.withLock { state -> (waiting: CheckedContinuation<Void, any Error>?, streaming: Bool) in
            switch state {
            case .waiting(let continuation):
                state = .ended
                return (continuation, false)
            case .streaming:
                state = .ended
                return (nil, true)
            case .initial, .cancelledBeforeStart, .ended:
                state = .ended
                return (nil, false)
            }
        }
        if let waiting = outcome.waiting {
            let failure = mapped ?? YTMError.unreadable
            waiting.resume(throwing: failure)
            stream.finish(throwing: failure)
        } else if outcome.streaming {
            if let mapped {
                stream.finish(throwing: mapped)
            } else {
                stream.finish()
            }
        }
    }

    private func failWaiting(_ error: any Error) {
        let waiting = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard case .waiting(let continuation) = state else { return nil }
            state = .ended
            return continuation
        }
        waiting?.resume(throwing: error)
        stream.finish(throwing: error)
    }
}

/// Follows a redirect only to an allowed host; any other ends the request with the redirect's own status, which
/// `HTTP.data` reports as refused.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = RedirectGuard()

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        HTTP.allowedRedirect(request)
    }
}

/// Keys and tokens go only to the host asked, never on through a redirect, which then fails as an error status
final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirects()

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// An upload's own delegate
final class UploadDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let report: PercentReport

    init(_ report: @escaping @Sendable (Double) -> Void) {
        self.report = PercentReport(report)
    }

    /// Within YouTube only, as an upload carries the account's cookies and the file
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        request.url.map { HTTP.isAllowed($0) && HTTP.isYouTube($0.host()) } == true ? request : nil
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        report(totalBytesSent, of: totalBytesExpectedToSend)
    }
}

/// Whole percents only, so a large file wakes the caller a hundred times at most
final class PercentReport: Sendable {
    private let report: @Sendable (Double) -> Void
    private let told = Mutex(-1)

    init(_ report: @escaping @Sendable (Double) -> Void) {
        self.report = report
    }

    func callAsFunction(_ done: Int64, of total: Int64) {
        guard total > 0 else { return }
        let percent = Int(min(done, total) * 100 / total)
        let changed = told.withLock { told in
            guard percent > told else { return false }
            told = percent
            return true
        }
        if changed { report(Double(percent) / 100) }
    }
}

extension YTMError {
    public static let blocked = YTMError(.refused, String(localized: "The app blocked a request to a site it doesn't use."))
    package static let offline = YTMError(.network, String(localized: "You're offline."))
    static let unreadable = YTMError(.network, String(localized: "The server's answer couldn't be read."))

    init(_ error: URLError) {
        let message = switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            Self.offline.message
        case .timedOut:
            String(localized: "The server took too long to answer.")
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            String(localized: "The server couldn't be reached.")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            String(localized: "A secure connection couldn't be made.")
        default:
            String(localized: "The connection failed.")
        }
        self.init(.network, message)
        constrained = error.networkUnavailableReason == .constrained
    }

    /// A redirect only gets here when `RedirectGuard` refused to follow it.
    init(status: Int) {
        let message = switch status {
        case 300..<400: String(localized: "The server sent the app to a site it doesn't use.")
        case 401, 403: String(localized: "The server refused the request (\(status)).")
        case 404: String(localized: "The server couldn't find that (404).")
        case 429: String(localized: "The server is limiting requests; try again in a moment.")
        case 500...: String(localized: "The server had a problem (\(status)).")
        default: String(localized: "The request failed (\(status)).")
        }
        self.init(.http, message, status: status)
    }
}
