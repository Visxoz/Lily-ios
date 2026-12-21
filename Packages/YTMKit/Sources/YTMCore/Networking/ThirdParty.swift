import Foundation
import os
import Synchronization

/// Lyrics and moving art sites, identical requests joined, a busy host rested
final class ThirdParty: Sendable {
    static let shared = ThirdParty()
    /// For a busy answer that names no time
    static let defaultHold: Duration = .seconds(60)
    /// So a wrong header can't silence a site for a day
    static let longestHold: Duration = .seconds(5 * 60)
    static let dataLimit = 16 << 20
    private static let log = Logger(subsystem: "Lily", category: "ThirdParty")

    /// Credentials too, so no one is given another's answer
    struct Request: Hashable, Sendable {
        let method: String?
        let url: URL?
        let headers: [String: String]?
        let body: Data?
        let cellular: Bool
        let expensive: Bool
        let constrained: Bool
        let timeout: TimeInterval
        let cachePolicy: URLRequest.CachePolicy
        let session: ObjectIdentifier

        init(_ request: URLRequest, on session: URLSession) {
            method = request.httpMethod
            url = request.url
            headers = request.allHTTPHeaderFields
            body = request.httpBody
            cellular = request.allowsCellularAccess
            expensive = request.allowsExpensiveNetworkAccess
            constrained = request.allowsConstrainedNetworkAccess
            timeout = request.timeoutInterval
            cachePolicy = request.cachePolicy
            self.session = ObjectIdentifier(session)
        }
    }

    private let calls = Joined<Request, Data>()
    /// When each busy host's hold ends, at most one per allowlisted host
    private let holds = Mutex<[String: ContinuousClock.Instant]>([:])

    /// Small metadata and scripts only, clips go straight to a file; `extra` admits one host for this request alone,
    /// which then may not redirect elsewhere
    func data(
        for request: URLRequest, session: URLSession = HTTP.api, limit: Int = ThirdParty.dataLimit, allowing extra: String? = nil
    ) async throws -> Data {
        let host = try admitted(request)
        return try await calls.value(for: Request(request, on: session)) {
            let body = try await HTTP.body(
                of: request, session: session, allowing: extra, sameHost: extra != nil, limit: limit
            ) { self.note($0, from: host) }
            guard let body else { throw YTMError(status: 413) }
            return body
        }
    }

    /// Each reader stops at its own point
    func chunks(for request: URLRequest, session: URLSession = HTTP.api) async throws -> AsyncThrowingStream<Data, any Error> {
        let host = try admitted(request)
        return try await HTTP.chunks(for: request, session: session, answered: { self.note($0, from: host) })
    }

    /// Not joined as each caller moves its own file
    func download(for request: URLRequest, session: URLSession = HTTP.clips) async throws -> URL {
        let host = try admitted(request)
        return try await HTTP.download(request, session: session, answered: { self.note($0, from: host) })
    }

    /// Ended holds are kept, so a past `now` asks whether any hold ran since
    func isHeld(_ host: String, at now: ContinuousClock.Instant = .now) -> Bool {
        holds.withLock { holds in holds[host].map { $0 > now } ?? false }
    }

    private func admitted(_ request: URLRequest) throws -> String {
        guard let host = request.url?.host()?.lowercased() else { throw YTMError.blocked }
        if isHeld(host) { throw YTMError(status: 429) }
        return host
    }

    func note(_ response: HTTPURLResponse, from host: String, at now: ContinuousClock.Instant = .now) {
        guard let hold = Self.hold(after: response, now: .now) else { return }
        let until = now + hold
        // A shorter hold never cuts a longer one short
        let lengthened = holds.withLock { holds in
            guard holds[host].map({ $0 < until }) ?? true else { return false }
            holds[host] = until
            return true
        }
        if lengthened {
            Self.log.notice("\(host, privacy: .public) is busy; leaving it alone for \(hold.components.seconds, privacy: .public) s")
        }
    }

    /// A 503 holds only for a `Retry-After`, a 429 always
    static func hold(after response: HTTPURLResponse, now: Date) -> Duration? {
        guard response.statusCode == 429 || response.statusCode == 503 else { return nil }
        let seconds = HTTP.retryAfterSeconds(in: response, now: now) ?? 0
        // Clamp before converting so an absurd header can't overflow the Duration
        let delay = Duration.seconds(min(max(seconds, 0), Double(longestHold.components.seconds)))
        if response.statusCode == 429 { return max(delay, defaultHold) }
        return delay > .zero ? delay : nil
    }
}
