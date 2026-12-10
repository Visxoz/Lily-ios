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
    private static let log = Logger(subsystem: "Lily", category: "ThirdParty")

    /// Credentials too, so no one is given another's answer
    struct Request: Hashable, Sendable {
        let method: String?
        let url: URL?
        let headers: [String: String]?
        let body: Data?
        let cellular: Bool
        let constrained: Bool
        let session: ObjectIdentifier

        init(_ request: URLRequest, on session: URLSession) {
            method = request.httpMethod
            url = request.url
            headers = request.allHTTPHeaderFields
            body = request.httpBody
            cellular = request.allowsExpensiveNetworkAccess
            constrained = request.allowsConstrainedNetworkAccess
            self.session = ObjectIdentifier(session)
        }
    }

    private let calls = Joined<Request, Data>()
    /// When each busy host's hold ends, at most one per allowlisted host
    private let holds = Mutex<[String: ContinuousClock.Instant]>([:])

    /// `HTTP.data`'s body, without retries
    func data(for request: URLRequest, session: URLSession = HTTP.api) async throws -> Data {
        let host = try admitted(request)
        return try await calls.value(for: Request(request, on: session)) { [self] in
            try await HTTP.data(for: request, session: session, answered: { note($0, from: host) }).0
        }
    }

    /// Not joined as each reader stops at its own point
    func bytes(for request: URLRequest, session: URLSession = HTTP.api) async throws -> URLSession.AsyncBytes {
        let host = try admitted(request)
        return try await HTTP.bytes(for: request, session: session, answered: { note($0, from: host) })
    }

    /// Not joined as each reader stops at its own point, yielding chunks directly
    func chunks(for request: URLRequest, session: URLSession = HTTP.api) async throws -> AsyncThrowingStream<Data, any Error> {
        let host = try admitted(request)
        return try await HTTP.chunks(for: request, session: session, answered: { [self] in note($0, from: host) })
    }

    /// Not joined as each caller moves its own file
    func download(for request: URLRequest, session: URLSession = HTTP.clips) async throws -> URL {
        let host = try admitted(request)
        return try await HTTP.download(request, session: session, answered: { note($0, from: host) })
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
        let given = response.value(forHTTPHeaderField: "Retry-After").flatMap { header -> Duration? in
            let text = header.trimmingCharacters(in: .whitespaces)
            let seconds = Int(text).map { Double($0) } ?? (try? Date(text, strategy: HTTP.date))?.timeIntervalSince(now)
            return seconds.flatMap { $0 > 0 ? Duration.seconds($0) : nil }
        }
        switch response.statusCode {
        case 429: return min(max(given ?? .zero, defaultHold), longestHold)
        case 503: return given.map { min($0, longestHold) }
        default: return nil
        }
    }
}
