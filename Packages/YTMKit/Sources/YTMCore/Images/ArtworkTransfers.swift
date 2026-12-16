import Foundation
import Synchronization

/// Rows, banners and offline downloads can all ask for the same bytes at different decode sizes
final class ArtworkTransfers: Sendable {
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

    func data(
        for request: URLRequest, stale: ImagePipeline.StaleCopy?, delegate: ArtworkDelegate, saving: Bool = false
    ) async throws -> Data {
        guard let url = request.url else { throw YTMError.blocked }
        // A speculative miss must never become a permanent offline tombstone
        if !saving, let until = missing.withLock({ $0.peek(url) }), until > .now {
            throw YTMError(status: 404)
        }
        let key = Key(
            url: url, allowsConstrained: request.allowsConstrainedNetworkAccess,
            reload: request.cachePolicy == .reloadIgnoringLocalCacheData
        )
        let priority: Joined<Key, Data>.Priority = delegate.priority == URLSessionTask.lowPriority
            ? .background(promote: delegate.promote) : .normal
        return try await pending.value(for: key, priority: priority) { [self] in
            do {
                let data = try await loader(request, stale, delegate, cache)
                _ = missing.withLock { $0.remove(url) }
                return data
            } catch let error as YTMError where error.status == 404 || error.status == 410 {
                missing.withLock { $0.set(.now + .seconds(60), for: url) }
                throw error
            }
        }
    }
}
