import Foundation

/// Lyrics sites other than YouTube, given little time as YouTube's own lyrics wait on them.
enum LyricsSite {
    /// Nil on a 404, which these sites answer a miss with. Items without a value are left out.
    static func get(_ host: String, _ path: String, _ items: KeyValuePairs<String, String?> = [:]) async throws -> Data? {
        guard let url = url(host, path, items) else { return nil }
        return try await send(URLRequest(url: url))
    }

    static func url(_ host: String, _ path: String, _ items: KeyValuePairs<String, String?> = [:]) -> URL? {
        var address = URLComponents()
        address.scheme = "https"
        address.host = host
        address.path = path
        if !items.isEmpty { address.percentEncodedQuery = query(items) }
        return address.url
    }

    /// `items` as a form or query, a "+" kept from being read as a space.
    static func query(_ items: KeyValuePairs<String, String?>) -> String? {
        var form = URLComponents()
        form.queryItems = items.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
        return form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    }

    /// A body that isn't JSON is a broken or anti-bot reply rather than no lyrics, so it shouldn't be cached as a miss
    static func json(_ data: Data) throws -> JSON {
        guard let json = try? JSON(data: data) else { throw YTMError.unreadable }
        return json
    }

    /// Distinguishes a site's genuine answer from a timeout, cancellation or thrown error
    enum TimedResult<T: Sendable>: Sendable {
        case answered(T)
        case failed
    }

    /// `fetch`'s answer, or nil on failure or once `deadline` passes.
    static func within<T: Sendable>(_ deadline: Duration, _ fetch: @escaping @Sendable () async throws -> T?) async -> T? {
        switch await withinResult(deadline, fetch) {
        case .answered(let value): value
        case .failed: nil
        }
    }

    /// Runs `fetch` up to `deadline`, keeping a genuine nil distinct from an error, timeout or cancellation
    static func withinResult<T: Sendable>(
        _ deadline: Duration, _ fetch: @escaping @Sendable () async throws -> T
    ) async -> TimedResult<T> {
        await withTaskGroup(of: TimedResult<T>.self) { group in
            group.addTask {
                do {
                    let value = try await fetch()
                    return Task.isCancelled ? .failed : .answered(value)
                } catch {
                    return .failed
                }
            }
            group.addTask {
                try? await Task.sleep(for: deadline)
                return .failed
            }
            defer { group.cancelAll() }
            return await group.next() ?? .failed
        }
    }

    static func send(_ request: URLRequest, limit: Int = ThirdParty.dataLimit, allowing extra: String? = nil) async throws -> Data? {
        do {
            return try await ThirdParty.shared.data(for: prepared(request), limit: limit, allowing: extra)
        } catch let error as YTMError where error.status == 404 {
            return nil
        }
    }

    /// The 4 s is how long the site may fall silent, not how long it may take.
    static func prepared(_ request: URLRequest) -> URLRequest {
        var request = request
        request.timeoutInterval = 4
        request.setValue("Lily", forHTTPHeaderField: "User-Agent")
        return request
    }
}
