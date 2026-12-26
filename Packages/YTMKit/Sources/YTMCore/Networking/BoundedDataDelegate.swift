import Foundation
import Synchronization

/// Accumulates response chunks up to `limit`, failing fast when `Content-Length` or received bytes exceed it
final class BoundedDataDelegate: NSObject, URLSessionDataDelegate, ResponseDelegate {
    typealias Outcome = HTTP.LimitedResponse

    private struct State {
        var continuation: CheckedContinuation<Outcome, any Error>?
        var response: HTTPURLResponse?
        var body = Data()
        var remaining = 0
        var expectedLength: Int64 = 0
        var reserved = false
        var settled = false
        /// Every connection went to an address `admittingAddress` takes, and at least one said where
        var admitted = false

        mutating func end() -> CheckedContinuation<Outcome, any Error>? {
            let waiting = continuation
            self = State(settled: true)
            return waiting
        }
    }

    private let state = Mutex(State())
    private let limit: Int
    private let policy: HTTP.BodyPolicy
    private let extraHost: String?
    private let sameHost: Bool
    private let answered: @Sendable (HTTPURLResponse) -> Void
    private let admittingAddress: (@Sendable (String) -> Bool)?

    init(
        limit: Int, policy: HTTP.BodyPolicy, extraHost: String?, sameHost: Bool,
        answered: @escaping @Sendable (HTTPURLResponse) -> Void, admittingAddress: (@Sendable (String) -> Bool)?
    ) {
        self.answered = answered
        self.admittingAddress = admittingAddress
        self.limit = limit
        self.policy = policy
        self.extraHost = extraHost
        self.sameHost = sameHost
    }

    /// Unredirected callers word their own failures, so they get a plain URLError
    private var unreadable: any Error {
        policy == .unredirected ? URLError(.badServerResponse) : YTMError.unreadable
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
        finish(.failure(CancellationError()))
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if policy == .unredirected {
            completionHandler(nil)
        } else {
            completionHandler(HTTP.allowedRedirect(request, from: task.originalRequest, allowing: extraHost, sameHost: sameHost))
        }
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
            finish(.failure(unreadable))
            completionHandler(.cancel)
            return
        }
        let status = http.statusCode
        let budget = policy == .api && status == 403 ? min(limit, 64 << 10) : limit
        // A second set of headers can't start a fresh budget or replace the first response.
        let first = state.withLock { state -> Bool in
            guard !state.settled, state.response == nil else { return false }
            state.response = http
            state.remaining = budget
            state.expectedLength = response.expectedContentLength
            return true
        }
        guard first else {
            finish(.failure(unreadable))
            completionHandler(.cancel)
            return
        }
        answered(http)
        if !(200..<300).contains(status) {
            switch policy {
            case .unredirected:
                // Callers inspect 3xx, 4xx and 5xx error bodies themselves
                break
            case .api where status == 403:
                // Only this error body tells us whether another attempt could help
                break
            case .conditional where status == 304, .api:
                finish(.success((Data(), http)))
                completionHandler(status == 304 || http.expectedContentLength == 0 ? .allow : .cancel)
                return
            default:
                finish(.failure(YTMError(status: status)))
                completionHandler(.cancel)
                return
            }
        }
        if response.expectedContentLength > Int64(budget) {
            finish(.success((nil, http)))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let overflow = state.withLock { state -> (CheckedContinuation<Outcome, any Error>, HTTPURLResponse)? in
            guard let http = state.response else { return nil }
            guard data.count <= state.remaining else {
                return state.end().map { ($0, http) }
            }
            state.remaining -= data.count
            // Most replies fit in a single delivery, keep that buffer as it is
            if state.body.isEmpty {
                state.body = data
            } else {
                if !state.reserved {
                    state.reserved = true
                    let expected = min(Int(clamping: state.expectedLength), limit)
                    state.body.reserveCapacity(max(expected, state.body.count + data.count))
                }
                state.body.append(data)
            }
            return nil
        }
        if let (waiting, response) = overflow {
            dataTask.cancel()
            waiting.resume(returning: (nil, response))
        }
    }

    /// Metrics land just before completion, which then fails closed without a verdict from here; none with an address
    /// is a connection that failed, left to completion to say so
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let admittingAddress else { return }
        let addresses = metrics.transactionMetrics.compactMap(\.remoteAddress)
        if addresses.contains(where: { !admittingAddress($0) }) { return finish(.failure(HTTP.NotPublic())) }
        if !addresses.isEmpty { state.withLock { $0.admitted = true } }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let settled = state.withLock { state -> (CheckedContinuation<Outcome, any Error>?, HTTPURLResponse?, Data, Bool) in
            let (response, body, admitted) = (state.response, state.body, state.admitted)
            return (state.end(), response, body, admitted)
        }
        guard let waiting = settled.0 else { return }
        if error == nil, admittingAddress != nil, !settled.3 {
            waiting.resume(throwing: HTTP.NotPublic())
        } else if let error {
            // API timeouts and unredirected calls keep raw URLErrors for their callers
            if policy != .api, policy != .unredirected, let urlError = error as? URLError {
                waiting.resume(throwing: HTTP.surfaced(urlError))
            } else {
                waiting.resume(throwing: error)
            }
        } else if let response = settled.1 {
            waiting.resume(returning: (settled.2, response))
        } else {
            waiting.resume(throwing: unreadable)
        }
    }

    private func finish(_ result: Result<Outcome, any Error>) {
        state.withLock { $0.end() }?.resume(with: result)
    }
}
