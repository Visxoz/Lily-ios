import Foundation

extension ImagePipeline {
    // Google's image CDNs all speak QUIC, so skip the TCP handshake on the first fetch
    private static let http3Domains = ["ytimg.com", "googleusercontent.com", "ggpht.com", "gstatic.com"]

    static func request(for url: URL, prefetch: Bool = false) -> URLRequest {
        var request = URLRequest(url: url)
        if let host = url.host(), http3Domains.contains(where: { HostAllowlist.isHost(host, within: $0) }) {
            request.assumesHTTP3Capable = true
        }
        if prefetch {
            request.allowsConstrainedNetworkAccess = false
            request.allowsExpensiveNetworkAccess = false
            // A visible row picking this up shouldn't wait twenty seconds for a stalled download
            request.timeoutInterval = 3
        }
        return request
    }

    static func revalidationRequest(for request: URLRequest, stale: StaleCopy?) -> URLRequest {
        var wireRequest = request
        guard let stale else { return wireRequest }
        wireRequest.cachePolicy = .reloadIgnoringLocalCacheData
        let hasETag = stale.etag.map(ETagStore.isValid) ?? false
        if !hasETag, let lastModified = stale.lastModified, parseHTTPDate(lastModified) != nil {
            wireRequest.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        return wireRequest
    }

    static func mediaData(
        for request: URLRequest, stale: StaleCopy?, priority: ArtworkPriority, cache: URLCache
    ) async throws -> Data {
        guard let url = request.url else { throw YTMError.blocked }
        let cacheRequest = URLRequest(url: url)
        let wireRequest = revalidationRequest(for: request, stale: stale)
        // Offline saves skip HTTP.media so URLCache doesn't write to SQLite only to delete it moments later
        let session = priority.cachesResponse ? HTTP.media : HTTP.api
        switch try await HTTP.conditionalData(
            for: wireRequest, etag: stale?.etag, session: session, limit: maxTransferBytes, configure: priority.configure
        ) {
        case .notModified(let http):
            guard let stale else { throw YTMError(status: 304) }
            if priority.cachesResponse, let refreshed = refreshedResponse(from: stale, notModified: http) {
                cache.storeCachedResponse(refreshed, for: cacheRequest)
            }
            return stale.data
        case .modified(let data, let http):
            guard http.statusCode == 200, !data.isEmpty else {
                cache.removeCachedResponse(for: cacheRequest)
                throw YTMError.unreadable
            }
            if priority.cachesResponse, wireRequest.cachePolicy == .reloadIgnoringLocalCacheData {
                cache.storeCachedResponse(CachedURLResponse(response: http, data: data), for: cacheRequest)
            }
            return data
        }
    }

    /// `url` at the size asked for, or nil if its host isn't on the allowlist
    static func requestURL(_ url: String, edge: Int, maxWidth: Int? = nil) -> URL? {
        ResolvedURL(url).requestURL(edge: edge, maxWidth: maxWidth)
    }
}
