import Foundation
import Synchronization

/// Passes response chunks directly on a task delegate so callers avoid byte-by-byte reads without making a new session
final class ChunkStreamDelegate: NSObject, URLSessionDataDelegate, ResponseDelegate {
    private enum State {
        case initial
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
            guard case .initial = state else { return true }
            state = .waiting(continuation)
            return false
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
                state = .ended
                return nil
            case .waiting(let continuation):
                state = .ended
                return continuation
            case .streaming, .ended:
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
            case .initial, .ended:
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
