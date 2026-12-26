import Foundation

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
        try await boundedData(
            for: request, session: session, limit: limit, policy: .success, allowing: extra, sameHost: sameHost, answered: answered
        ).body
    }

    /// Lands in a temp file for the caller to move so a big body never sits in memory, bounded and never retried
    static func download(
        _ request: URLRequest, session: URLSession, limit: Int = 32 << 20,
        answered: @escaping @Sendable (HTTPURLResponse) -> Void = { _ in }
    ) async throws -> URL {
        guard let url = request.url, isAllowed(url) else { throw YTMError.blocked }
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
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        let delegate = BoundedDataDelegate(
            limit: limit, policy: policy, extraHost: extra, sameHost: sameHost, answered: answered, admittingAddress: admittingAddress
        )
        return try await receive(task, using: delegate, configure: configure)
    }

    static func receive<Delegate: ResponseDelegate>(
        _ task: URLSessionTask, using delegate: Delegate, configure: @Sendable (URLSessionTask) -> Void = { _ in }
    ) async throws -> Delegate.Answer {
        // Set before the task can start or be cancelled, so its end always reaches the delegate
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

protocol ResponseDelegate: URLSessionTaskDelegate {
    associatedtype Answer: Sendable

    /// True if cancellation got here before the task started
    func start(_ continuation: CheckedContinuation<Answer, any Error>) -> Bool
    func cancel()
}
