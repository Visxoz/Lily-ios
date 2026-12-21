import Foundation
import Synchronization

extension HTTP {
    /// Result of a conditional GET, either a fresh body or an unchanged 304
    enum ConditionalData: Sendable {
        case modified(Data, HTTPURLResponse)
        case notModified(HTTPURLResponse)
    }

    enum BodyPolicy {
        case success
        case conditional
        case api
        case unredirected
    }

    /// Even an oversized reply has headers for cookie rotation and throttling
    typealias LimitedResponse = (body: Data?, response: HTTPURLResponse)

    /// A conditional read checks the size as chunks arrive, including when the server omits the length
    static func conditionalData(
        for request: URLRequest, etag: String?, session: URLSession = api,
        allowing extra: String? = nil, limit: Int = 2 << 20,
        configure: @Sendable (URLSessionTask) -> Void = { _ in }
    ) async throws -> ConditionalData {
        var request = request
        if let etag, ETagStore.isValid(etag) {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await boundedData(
            for: request, session: session, limit: limit, policy: .conditional, allowing: extra, configure: configure
        )
        if response.statusCode == 304 { return .notModified(response) }
        guard let data else { throw YTMError(status: 413) }
        return .modified(data, response)
    }

    /// Metadata streams have a ceiling even if the producer outruns the reader
    static func chunks(
        for request: URLRequest, session: URLSession = api, limit: Int = 8 << 20,
        answered: @escaping @Sendable (HTTPURLResponse) -> Void = { _ in }
    ) async throws -> AsyncThrowingStream<Data, any Error> {
        guard let url = request.url, isAllowed(url) else { throw YTMError.blocked }
        guard limit >= 0 else { throw YTMError(status: 413) }
        try Task.checkCancellation()
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        let task = session.dataTask(with: request)
        let delegate = ChunkStreamDelegate(stream: continuation, limit: limit, answered: answered)
        continuation.onTermination = { termination in
            if case .cancelled = termination { task.cancel() }
        }
        try await receive(task, using: delegate)
        if Task.isCancelled {
            task.cancel()
            throw CancellationError()
        }
        return stream
    }

    /// Nil past `limit`, `extra` admitting one more host, `sameHost` refusing a redirect to any other
    static func body(
        of request: URLRequest, session: URLSession = api, allowing extra: String? = nil, sameHost: Bool = false, limit: Int,
        answered: @escaping @Sendable (HTTPURLResponse) -> Void = { _ in }
    ) async throws -> Data? {
        guard limit >= 0 else { return nil }
        return try await boundedData(
            for: request, session: session, limit: limit, policy: .success, allowing: extra, sameHost: sameHost, answered: answered
        ).body
    }

    /// Lands in a temp file for the caller to move so a big body never sits in memory, bounded and never retried
    static func download(
        _ request: URLRequest, session: URLSession, limit: Int = 32 << 20,
        answered: @escaping @Sendable (HTTPURLResponse) -> Void = { _ in }
    ) async throws -> URL {
        guard let url = request.url, isAllowed(url) else { throw YTMError.blocked }
        guard limit >= 0 else { throw YTMError(status: 413) }
        try Task.checkCancellation()
        let task = session.downloadTask(with: request)
        return try await receive(task, using: BoundedDownloadDelegate(limit: Int64(limit), answered: answered))
    }

    /// Reads response chunks on a task delegate up to `limit`, avoiding byte-by-byte async iteration
    /// `admittingAddress` refuses the answer if any connection went to an address it turns down
    static func boundedData(
        for request: URLRequest, session: URLSession, limit: Int,
        policy: BodyPolicy, allowing extra: String? = nil, sameHost: Bool = false,
        configure: @Sendable (URLSessionTask) -> Void = { _ in },
        answered: @escaping @Sendable (HTTPURLResponse) -> Void = { _ in },
        admittingAddress: (@Sendable (String) -> Bool)? = nil
    ) async throws -> LimitedResponse {
        guard let url = request.url, isAllowed(url, allowing: extra) else { throw YTMError.blocked }
        guard limit >= 0 else { throw YTMError(status: 413) }
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        let delegate = BoundedDataDelegate(
            limit: limit, policy: policy, extraHost: extra, sameHost: sameHost, answered: answered, admittingAddress: admittingAddress
        )
        return try await receive(task, using: delegate, configure: configure)
    }

    private static func receive<Delegate: ResponseDelegate>(
        _ task: URLSessionTask, using delegate: Delegate, configure: @Sendable (URLSessionTask) -> Void = { _ in }
    ) async throws -> Delegate.Answer {
        task.delegate = delegate
        configure(task)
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
}

private protocol ResponseDelegate: URLSessionTaskDelegate {
    associatedtype Answer: Sendable

    /// True if cancellation got here before the task started
    func start(_ continuation: CheckedContinuation<Answer, any Error>) -> Bool
    func cancel()
}

/// Accumulates response chunks up to `limit`, failing fast when `Content-Length` or received bytes exceed it
private final class BoundedDataDelegate: NSObject, URLSessionDataDelegate, ResponseDelegate {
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

/// Passes response chunks directly on a task delegate so callers avoid byte-by-byte reads without making a new session
private final class ChunkStreamDelegate: NSObject, URLSessionDataDelegate, ResponseDelegate {
    private enum State {
        case initial
        case cancelledBeforeStart
        case waiting(CheckedContinuation<Void, any Error>)
        case streaming(remaining: Int)
        case ended
    }

    private let state = Mutex<State>(.initial)
    private let stream: AsyncThrowingStream<Data, any Error>.Continuation
    private let limit: Int
    private let answered: @Sendable (HTTPURLResponse) -> Void

    init(stream: AsyncThrowingStream<Data, any Error>.Continuation, limit: Int, answered: @escaping @Sendable (HTTPURLResponse) -> Void) {
        self.stream = stream
        self.limit = limit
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
        completionHandler(HTTP.allowedRedirect(request, from: task.originalRequest))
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
            state = .streaming(remaining: limit)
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
        guard !data.isEmpty else { return }
        let allowed = state.withLock { state -> Int? in
            guard case .streaming(let remaining) = state else { return nil }
            state = data.count > remaining ? .ended : .streaming(remaining: remaining - data.count)
            return min(data.count, remaining)
        }
        guard let allowed else { return }
        if allowed == data.count {
            stream.yield(data)
        } else {
            // Copy a short prefix so its backing store can't keep a much larger chunk alive
            if allowed > 0 { stream.yield(data.subdata(in: data.startIndex..<(data.startIndex + allowed))) }
            stream.finish(throwing: YTMError(status: 413))
            dataTask.cancel()
        }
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

/// Bounds a file download to `limit` bytes, moving only verified 2xx bodies out before URLSession removes its temp file
private final class BoundedDownloadDelegate: NSObject, URLSessionDownloadDelegate, ResponseDelegate {
    private struct State {
        var continuation: CheckedContinuation<URL, any Error>?
        var settled = false
        var reportedAnswer = false

        mutating func end() -> CheckedContinuation<URL, any Error>? {
            let waiting = continuation
            continuation = nil
            settled = true
            return waiting
        }
    }

    private let state = Mutex(State())
    private let limit: Int64
    private let answered: @Sendable (HTTPURLResponse) -> Void

    init(limit: Int64, answered: @escaping @Sendable (HTTPURLResponse) -> Void) {
        self.limit = limit
        self.answered = answered
    }

    func start(_ continuation: CheckedContinuation<URL, any Error>) -> Bool {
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
        completionHandler(HTTP.allowedRedirect(request, from: task.originalRequest))
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            reportAnswer(http)
            finish(.failure(YTMError(status: http.statusCode)))
            downloadTask.cancel()
            return
        }
        guard totalBytesWritten <= limit, totalBytesExpectedToWrite <= limit else {
            reportAnswer(downloadTask.response as? HTTPURLResponse)
            finish(.failure(YTMError(status: 413)))
            downloadTask.cancel()
            return
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let url = downloadTask.response?.url, !HTTP.isAllowed(url) {
            finish(.failure(YTMError.blocked))
            return
        }
        let http = downloadTask.response as? HTTPURLResponse
        reportAnswer(http)
        let status = http?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            finish(.failure(YTMError(status: status)))
            return
        }
        if let size = try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) > limit {
            finish(.failure(YTMError(status: 413)))
            return
        }
        guard state.withLock({ !$0.settled }) else { return }
        let destination = URL.temporaryDirectory.appending(path: "ytm-dl-\(UUID().uuidString)", directoryHint: .notDirectory)
        do {
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            finish(.failure(error))
            return
        }
        if !finish(.success(destination)) {
            try? FileManager.default.removeItem(at: destination)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let http = task.response as? HTTPURLResponse
        reportAnswer(http)
        if let error {
            let mapped: any Error = (error as? URLError).map(HTTP.surfaced) ?? error
            finish(.failure(mapped))
        } else if let http, !(200..<300).contains(http.statusCode) {
            finish(.failure(YTMError(status: http.statusCode)))
        } else {
            finish(.failure(YTMError.unreadable))
        }
    }

    private func reportAnswer(_ http: HTTPURLResponse?) {
        guard let http else { return }
        let shouldReport = state.withLock { state -> Bool in
            guard !state.reportedAnswer else { return false }
            state.reportedAnswer = true
            return true
        }
        if shouldReport { answered(http) }
    }

    @discardableResult
    private func finish(_ result: Result<URL, any Error>) -> Bool {
        let (waiting, won) = state.withLock { state -> (CheckedContinuation<URL, any Error>?, Bool) in
            guard !state.settled else { return (nil, false) }
            return (state.end(), true)
        }
        waiting?.resume(with: result)
        return won
    }
}
