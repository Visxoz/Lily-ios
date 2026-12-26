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
        Shazam.host,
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

    /// As above, else the seconds in a service's own `resetHeader`
    static func retryAfterSeconds(in response: HTTPURLResponse, orReset resetHeader: String, now: Date = .now) -> Double? {
        if let seconds = retryAfterSeconds(in: response, now: now) { return seconds }
        guard let header = response.value(forHTTPHeaderField: resetHeader),
              let seconds = Double(header.trimmingCharacters(in: .whitespacesAndNewlines)), seconds.isFinite
        else { return nil }
        return seconds
    }

    /// Finite `seconds` a server asked for, kept to `bounds` and to the millisecond
    static func wait(_ seconds: Double, within bounds: ClosedRange<Double>) -> Duration {
        .milliseconds(Int((min(max(seconds, bounds.lowerBound), bounds.upperBound) * 1000).rounded()))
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

    /// The host of a URL with no userinfo on the default TLS port, as anything else could smuggle a request elsewhere
    private static func plainHost(of url: URL, scheme expected: [UInt8]) -> String? {
        guard let scheme = url.scheme, matchesASCII(scheme, lowercase: expected),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host(), !host.isEmpty
        else { return nil }
        return host
    }

    private static func isSameHost(_ lhs: String, _ rhs: String) -> Bool {
        lhs.lowercased() == rhs.lowercased()
    }

    /// `extra` is one more exact host, for this request alone
    static func isAllowed(_ url: URL, allowing extra: String? = nil) -> Bool {
        guard let rawHost = plainHost(of: url, scheme: httpsScheme) else { return false }
        if domains.contains(where: { HostAllowlist.isHost(rawHost, within: $0) }) { return true }
        if let extra, isSameHost(rawHost, extra) { return true }
        let host = rawHost.utf8.allSatisfy({ $0 < 0x80 && !($0 >= 65 && $0 <= 90) }) ? rawHost : rawHost.lowercased()
        return hosts.contains(host)
    }

    /// A stream's own URL, which only Google's video hosts serve
    static func isStream(_ url: URL) -> Bool {
        plainHost(of: url, scheme: httpsScheme).map { HostAllowlist.isHost($0, within: "googlevideo.com") } ?? false
    }

    /// A lossless stream's URL, which Monochrome points at whatever storage it uses: a public DNS name only, never
    /// an IP or a private-network name, nor one of Lily's allowlisted hosts or Google's; where it resolves is checked apart
    static func isLosslessStream(_ url: URL) -> Bool {
        guard let host = plainHost(of: url, scheme: httpsScheme)?.lowercased(), isPublicName(host) else { return false }
        return !isAllowed(url)
    }

    /// Names only private networks or nothing resolve under
    private static let privateSuffixes = [
        "local", "localhost", "internal", "lan", "home", "home.arpa", "intranet", "corp", "test", "invalid", "example", "onion",
    ]

    /// Two or more labels of a–z, 0–9 and inner hyphens under a letters-only TLD, which rules out an IP literal in
    /// any form, a single label and a trailing dot
    static func isPublicName(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2, let tld = labels.last, tld.utf8.count >= 2,
              tld.utf8.allSatisfy({ (97...122).contains($0) }),
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                      && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              })
        else { return false }
        return !privateSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Discord's gateway only, over TLS on the standard port, as Jam's relay has its own check below
    static func isAllowedSocket(_ url: URL) -> Bool {
        plainHost(of: url, scheme: wssScheme).map { HostAllowlist.isHost($0, within: "discord.gg") } ?? false
    }

    static func isJamRelay(_ url: URL) -> Bool {
        guard let host = plainHost(of: url, scheme: wssScheme) else { return false }
        return isSameHost(host, JamConfiguration.relayHost)
    }

    /// youtube.com or a subdomain: the only hosts sent or let set the account's cookies.
    static func isYouTube(_ host: String?) -> Bool {
        host.map { HostAllowlist.isHost($0, within: "youtube.com") } ?? false
    }

    /// Any of these pins a request to its own host, as they'd leak a login or token to a CDN
    private static let credentialHeaders = ["Authorization", "Cookie", "X-Tidal-Token", "X-Goog-Visitor-Id"]

    /// Public artwork can hop between CDNs, but a signed request or one with a body stays on its own host
    /// `sameHost` keeps even an anonymous read there, for a script the app runs
    static func allowedRedirect(
        _ request: URLRequest, from original: URLRequest?, allowing extra: String? = nil, sameHost: Bool = false
    ) -> URLRequest? {
        guard let original, let source = original.url?.host(), let target = request.url,
              let targetHost = target.host(), isAllowed(target, allowing: extra)
        else { return nil }
        let crosses = !isSameHost(source, targetHost)
        guard !(sameHost && crosses) else { return nil }
        func isAnonymousRead(_ hop: URLRequest) -> Bool {
            guard hop.httpMethod == "GET" || hop.httpMethod == "HEAD", hop.httpBody == nil, hop.httpBodyStream == nil
            else { return false }
            return credentialHeaders.allSatisfy { hop.value(forHTTPHeaderField: $0) == nil }
        }
        var next = request
        if crosses {
            guard isAnonymousRead(original), isAnonymousRead(request) else { return nil }
            next.setValue(nil, forHTTPHeaderField: "Referer")
        }
        if !original.allowsExpensiveNetworkAccess { next.allowsExpensiveNetworkAccess = false }
        if !original.allowsConstrainedNetworkAccess { next.allowsConstrainedNetworkAccess = false }
        if !original.allowsCellularAccess { next.allowsCellularAccess = false }
        return next
    }

    /// Nothing is cached and no cookie is kept: the signed-in Cookie header is set per request from the Keychain.
    static let api: URLSession = {
        let config = uncached()
        // A request that has not answered in 15 s is not going to.
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        return session(config)
    }()

    /// The lossless probe, to a host Monochrome picks, so nothing of it, Alt-Svc included, outlives the launch
    static let lossless: URLSession = {
        let config = uncached(.ephemeral)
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

    /// Default keeps TLS session tickets and Alt-Svc across launches while caching no bodies or cookies
    private static func uncached(_ config: URLSessionConfiguration = .default) -> URLSessionConfiguration {
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    /// Every session keeps no cookies, goes through the user's proxy and checks its redirects.
    private static func session(
        _ config: URLSessionConfiguration, delegate: any URLSessionTaskDelegate = RedirectGuard.shared
    ) -> URLSession {
        config.urlCredentialStorage = nil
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

    /// Checks the host, fails outside 2xx without leaking URLs and retries 5xx, 429, stray 403 or timeouts.
    /// `refusals` paces attempts, `sign` sets headers per turn and `answered` sees every response.
    /// `retriesLost` also retries a connection lost midway, for reads only as an edit may already have been made.
    static func data(
        for request: URLRequest, session: URLSession = api, retries: Int = 0, retriesLost: Bool = false, refusals: Refusals? = nil,
        limit: Int = 32 << 20, retryDelay: (Int) -> Duration = HTTP.retryDelay(after:),
        sign: (inout URLRequest) async throws -> Void = { _ in },
        answered: (HTTPURLResponse) async -> Void = { _ in }
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, isAllowed(url) else { throw YTMError.blocked }
        var attempt = 0
        while true {
            let paused = await refusals?.waitForTurn() ?? false
            try Task.checkCancellation()
            var signed = request
            try await sign(&signed)
            try Task.checkCancellation()
            var minimumDelay = Duration.zero
            do {
                let (data, http) = try await boundedData(for: signed, session: session, limit: limit, policy: .api)
                await answered(http)
                guard let data else { throw YTMError(status: http.statusCode == 403 ? 403 : 413) }
                let refused = isStrayRefusal(status: http.statusCode, body: data)
                refusals?.answered(refused: refused)
                if (200..<300).contains(http.statusCode) { return (data, http) }
                // Refused even after a pause: failing beats holding the caller through another.
                guard attempt < retries, refused || isTransient(status: http.statusCode), !(paused && refused) else {
                    throw YTMError(status: http.statusCode)
                }
                if let seconds = retryAfterSeconds(in: http), seconds > 0 {
                    // Don't retry early or hold the screen past our usual retry window
                    guard seconds <= 5 else { throw YTMError(status: http.statusCode) }
                    minimumDelay = .seconds(seconds)
                }
            } catch let error as URLError {
                let lost = retriesLost && error.code == .networkConnectionLost
                guard attempt < retries, lost || error.code == .timedOut else {
                    guard lost, attempt > 0 else { throw surfaced(error) }
                    var failure = YTMError(error)
                    failure.retried = true
                    throw failure
                }
            }
            try await Task.sleep(for: max(minimumDelay, retryDelay(attempt)))
            attempt += 1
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
    static func unredirected(
        _ request: URLRequest, session: URLSession = api, limit: Int = 4 << 20
    ) async throws -> (Data, HTTPURLResponse) {
        let (data, http) = try await boundedData(for: request, session: session, limit: limit, policy: .unredirected)
        guard let data else { throw URLError(.dataLengthExceedsMaximum) }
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
    public static func allows(_ url: URL) -> Bool { HTTP.isStream(url) }
    public static func allowsLossless(_ url: URL) -> Bool { HTTP.isLosslessStream(url) }

    /// `host` is `domain` or one of its subdomains, whatever the case of either.
    public static func isHost(_ host: some StringProtocol, within domain: String) -> Bool {
        let hostUTF8 = host.utf8
        let domainUTF8 = domain.utf8
        let hostCount = hostUTF8.count
        let domainCount = domainUTF8.count
        guard domainCount > 0 else { return false }
        func fallback() -> Bool {
            let (hLower, dLower) = (host.lowercased(), domain.lowercased())
            return !hLower.hasPrefix(".") && (hLower == dLower || hLower.hasSuffix("." + dLower))
        }
        guard hostCount >= domainCount else {
            return (hostUTF8.contains(where: { $0 >= 0x80 }) || domainUTF8.contains(where: { $0 >= 0x80 })) ? fallback() : false
        }
        let offset = hostCount - domainCount
        var hostIndex = hostUTF8.startIndex
        if offset > 0 {
            let dotIndex = hostUTF8.index(hostIndex, offsetBy: offset - 1)
            guard dotIndex > hostUTF8.startIndex, hostUTF8[hostUTF8.startIndex] != UInt8(ascii: "."), hostUTF8[dotIndex] == UInt8(ascii: ".") else {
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

/// Follows a redirect only to an allowed host; any other ends the request with the redirect's own status, which
/// `HTTP.data` reports as refused.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = RedirectGuard()

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        HTTP.allowedRedirect(request, from: task.originalRequest)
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
        // Reports under the lock, so concurrent callers can't swap two percents
        told.withLock { told in
            guard percent > told else { return }
            told = percent
            report(Double(percent) / 100)
        }
    }
}

extension YTMError {
    public static let blocked = YTMError(.refused, String(localized: "The app blocked a request to a site it doesn't use."))
    package static let offline: YTMError = {
        var error = YTMError(.network, String(localized: "You're offline."))
        error.definiteOffline = true
        return error
    }()
    package static let unreadable = YTMError(.network, String(localized: "The server's answer couldn't be read."))
    static let unsendable = YTMError(.parse, String(localized: "The request couldn't be made."))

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
        let reason = error.networkUnavailableReason
        constrained = reason == .constrained || reason == .expensive
        definiteOffline = switch error.code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: reason == nil
        default: false
        }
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
