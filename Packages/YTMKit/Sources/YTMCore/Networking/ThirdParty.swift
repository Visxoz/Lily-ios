import Foundation
import os
import Synchronization

/// Other people's free services, the lyrics and moving art sites, where a request identical to one under way joins it
/// and a host saying it's busy is left alone a while, its requests failing at once as a busy answer would
final class ThirdParty: Sendable {
    static let shared = ThirdParty()
    /// For a busy answer that names no time
    static let defaultHold: Duration = .seconds(60)
    /// So a wrong header can't silence a site for a day
    static let longestHold: Duration = .seconds(5 * 60)
    private static let log = Logger(subsystem: "Lily", category: "ThirdParty")

    /// Everything that shapes the answer, credentials too, so no one is given another's
    struct Request: Hashable, Sendable {
        let method: String?
        let url: URL?
        let headers: [String: String]?
        let body: Data?
        let cellular: Bool
        let session: ObjectIdentifier

        init(_ request: URLRequest, on session: URLSession) {
            method = request.httpMethod
            url = request.url
            headers = request.allHTTPHeaderFields
            body = request.httpBody
            cellular = request.allowsExpensiveNetworkAccess
            self.session = ObjectIdentifier(session)
        }
    }

    private let calls = Joined<Request, Data>()
    /// Until when each busy host is left alone, never more than the allowlist's few
    private let holds = Mutex<[String: ContinuousClock.Instant]>([:])

    /// `HTTP.data`'s body, without retries
    func data(for request: URLRequest, session: URLSession = HTTP.api) async throws -> Data {
        let host = try admitted(request)
        return try await calls.value(for: Request(request, on: session)) { [self] in
            try await HTTP.data(for: request, session: session, answered: { note($0, from: host) }).0
        }
    }

    /// `HTTP.bytes`'s answer, never joined as each reader stops at its own point
    func bytes(for request: URLRequest) async throws -> URLSession.AsyncBytes {
        let host = try admitted(request)
        return try await HTTP.bytes(for: request, answered: { note($0, from: host) })
    }

    /// Whether a hold on `host` runs past `now`, and as ended holds are kept until a longer one replaces them, for a
    /// past `now` whether there was one at any time since
    func isHeld(_ host: String, at now: ContinuousClock.Instant = .now) -> Bool {
        holds.withLock { holds in holds[host].map { $0 > now } ?? false }
    }

    /// The request's host, unless it is on hold
    private func admitted(_ request: URLRequest) throws -> String {
        guard let host = request.url?.host()?.lowercased() else { throw YTMError.blocked }
        if isHeld(host) { throw YTMError(status: 429) }
        return host
    }

    func note(_ response: HTTPURLResponse, from host: String, at now: ContinuousClock.Instant = .now) {
        guard let hold = Self.hold(after: response, now: .now) else { return }
        let until = now + hold
        // Only ever lengthened, so a shorter hold never cuts a longer one short
        let lengthened = holds.withLock { holds in
            guard holds[host].map({ $0 < until }) ?? true else { return false }
            holds[host] = until
            return true
        }
        if lengthened {
            Self.log.notice("\(host, privacy: .public) is busy; leaving it alone for \(hold.components.seconds, privacy: .public) s")
        }
    }

    /// How long a host is left alone after `response`, within `longestHold`, a 429 for at least `defaultHold` and a 503
    /// only for a `Retry-After` in seconds or as an HTTP date, nil for any other answer
    static func hold(after response: HTTPURLResponse, now: Date) -> Duration? {
        let given = response.value(forHTTPHeaderField: "Retry-After").flatMap { header -> Duration? in
            let text = header.trimmingCharacters(in: .whitespaces)
            let seconds = Int(text).map { Double($0) } ?? (try? Date(text, strategy: ImagePipeline.httpDate))?.timeIntervalSince(now)
            return seconds.flatMap { $0 > 0 ? Duration.seconds($0) : nil }
        }
        switch response.statusCode {
        case 429: return min(max(given ?? .zero, defaultHold), longestHold)
        case 503: return given.map { min($0, longestHold) }
        default: return nil
        }
    }
}
