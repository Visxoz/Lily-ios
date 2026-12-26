import Foundation
import Synchronization

/// Bounds a file download to `limit` bytes, moving only verified 2xx bodies out before URLSession removes its temp file
final class BoundedDownloadDelegate: NSObject, URLSessionDownloadDelegate, ResponseDelegate {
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
