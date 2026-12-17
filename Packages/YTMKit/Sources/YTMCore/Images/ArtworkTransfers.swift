import Foundation
import Synchronization

/// Rows, banners and offline downloads can all ask for the same bytes at different decode sizes
final class ArtworkTransfers: Sendable {
    enum Use: Sendable {
        case display(larger: [URL] = [])
        case prefetch(larger: [URL], priority: ArtworkPriority = .prefetch)
        case save

        var taskPriority: ArtworkPriority {
            switch self {
            case .display: .onDemand
            case .prefetch(_, let priority): priority
            case .save: .save
            }
        }

        var checksMisses: Bool {
            if case .save = self { return false }
            return true
        }
    }

    struct Result: Sendable {
        let data: Data
        let url: URL
    }

    private struct Key: Hashable {
        let url: URL
        let allowsConstrained: Bool
        let reload: Bool
    }

    private let pending = Joined<Key, Data>()
    private let missing = Mutex(LRUCache<URL, ContinuousClock.Instant>(limit: 128))
    private let loader: ImagePipeline.DataLoader
    private let cache: URLCache

    var waiterCount: Int { get async { await pending.waiterCount } }

    init(loader: @escaping ImagePipeline.DataLoader, cache: URLCache) {
        self.loader = loader
        self.cache = cache
    }

    func clearMisses() {
        missing.withLock { $0.removeAll() }
    }

    func data(for request: URLRequest, stale: ImagePipeline.StaleCopy?, use: Use = .display()) async throws -> Result {
        try await load(request, stale: stale, use: use, on: pending)
    }

    // Check and register on the same actor so a row and a prefetch can't both start the transfer
    private func load(
        _ request: URLRequest, stale: ImagePipeline.StaleCopy?, use: Use, on pending: isolated Joined<Key, Data>
    ) async throws -> Result {
        guard let url = request.url else { throw YTMError.blocked }
        let key = Key(
            url: url, allowsConstrained: request.allowsConstrainedNetworkAccess,
            reload: request.cachePolicy == .reloadIgnoringLocalCacheData
        )
        let taskPriority = use.taskPriority
        let priority: Joined<Key, Data>.Priority = taskPriority.joined()
        if case .prefetch(let larger, _) = use {
            // No prefetch should keep a visible request alive once its view has gone
            func busy(_ url: URL) -> Bool {
                for reload in [false, true] {
                    if pending.isRunning(Key(url: url, allowsConstrained: true, reload: reload))
                        || pending.isRunning(Key(url: url, allowsConstrained: false, reload: reload)) { return true }
                }
                return false
            }
            guard !busy(url), !larger.contains(where: busy) else { throw CancellationError() }
        } else if !key.reload, !pending.isRunning(key) {
            // Take the bytes straight from the prefetch as URLCache may still be writing them
            let restricted = Key(url: url, allowsConstrained: false, reload: false)
            if let data = try? await pending.runningValue(for: restricted, priority: priority) {
                return Result(data: data, url: url)
            }
            try Task.checkCancellation()
            // Join an in-flight larger tier of the same crop instead of starting a duplicate smaller transfer
            if case .display(let larger) = use {
                joining: for largerURL in larger {
                    for allowsConstrained in [true, false] {
                        // Someone may have started the exact tier while we waited, so share that one
                        guard !pending.isRunning(key) else { break joining }
                        let largerKey = Key(url: largerURL, allowsConstrained: allowsConstrained, reload: false)
                        if let data = try? await pending.runningValue(for: largerKey, priority: priority) {
                            return Result(data: data, url: largerURL)
                        }
                        try Task.checkCancellation()
                    }
                }
            }
        }
        // A save can retry a miss and a visible row can join that retry
        if use.checksMisses, let until = missing.withLock({ $0.peek(url) }), until > .now, !pending.isRunning(key) {
            throw YTMError(status: 404)
        }
        let data = try await pending.value(for: key, priority: priority) { [self] in
            do {
                let data = try await loader(request, stale, taskPriority, cache)
                _ = missing.withLock { $0.remove(url) }
                return data
            } catch let error as YTMError where error.status == 404 || error.status == 410 {
                missing.withLock { $0.set(.now + .seconds(60), for: url) }
                throw error
            }
        }
        return Result(data: data, url: url)
    }
}
