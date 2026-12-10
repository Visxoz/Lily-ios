import Foundation

enum DiscordAPI {
    enum AssetLookupResult: Equatable, Sendable {
        case resolved(String)
        case unauthorized
        case rateLimited(retryAfter: Duration)
        case failed
    }

    private static let meURL = URL(string: "https://discord.com/api/v10/users/@me")
    private static let defaultRateLimit: Duration = .seconds(60)
    private static let minRateLimitSeconds = 5.0
    private static let maxRateLimitSeconds = 1800.0

    private struct AssetRequest: Encodable {
        let urls: [String]
    }

    private struct AssetItem: Decodable {
        let externalAssetPath: String?

        private enum CodingKeys: String, CodingKey {
            case externalAssetPath = "external_asset_path"
        }
    }

    @concurrent
    static func fetchCurrentUser(accessToken: String, session: URLSession = HTTP.api) async throws -> DiscordUser {
        guard DiscordOAuth.isSafeToken(accessToken) else {
            throw YTMError(.refused, String(localized: "Discord didn't accept that sign-in."))
        }
        guard let url = meURL, HTTP.isAllowed(url) else { throw YTMError.blocked }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, http) = try await perform(request, session: session)
        switch http.statusCode {
        case 200..<300:
            guard let user = try? JSONDecoder().decode(DiscordUser.self, from: data),
                  !user.id.isEmpty, !user.username.isEmpty
            else {
                throw YTMError(.parse, String(localized: "Discord's answer couldn't be read."))
            }
            return user
        case 401, 403:
            throw YTMError(.refused, String(localized: "Discord didn't accept that sign-in."), status: http.statusCode)
        case 429:
            throw YTMError(.http, String(localized: "Discord is limiting requests, try again in a moment."), status: 429)
        default:
            throw YTMError(status: http.statusCode)
        }
    }

    /// Discord's v9 external-assets endpoint refuses requests without iOS client headers even with a Bearer token
    @concurrent
    static func resolveExternalAsset(
        url: String, accessToken: String, applicationID: String = DiscordPresenceService.applicationID, session: URLSession = HTTP.api
    ) async -> AssetLookupResult {
        guard DiscordOAuth.isSafeToken(accessToken),
              !applicationID.isEmpty,
              applicationID.allSatisfy({ $0.isASCII && $0.isNumber }),
              let endpoint = URL(string: "https://discord.com/api/v9/applications/\(applicationID)/external-assets"),
              HTTP.isAllowed(endpoint),
              let body = try? JSONEncoder().encode(AssetRequest(urls: [url]))
        else { return .failed }
        var request = externalAssetRequest(url: endpoint, accessToken: accessToken)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (data, http) = try? await perform(request, session: session) else { return .failed }
        switch http.statusCode {
        case 200..<300:
            guard let items = try? JSONDecoder().decode([AssetItem].self, from: data),
                  let rawPath = items.first?.externalAssetPath
            else { return .failed }
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .failed }
            let assetKey = trimmed.hasPrefix("mp:") ? trimmed : "mp:" + trimmed
            guard assetKey.utf16.count <= DiscordActivity.maxAssetKeyLength else { return .failed }
            return .resolved(assetKey)
        case 401:
            return .unauthorized
        case 429:
            return .rateLimited(retryAfter: parseRetryAfter(response: http, body: data))
        default:
            return .failed
        }
    }

    static func parseRetryAfter(response: HTTPURLResponse, body: Data, now: Date = .now) -> Duration {
        if let header = response.value(forHTTPHeaderField: "Retry-After") {
            let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
            if let seconds = Double(trimmed), seconds.isFinite {
                return clampedRetry(seconds)
            }
            if let date = try? Date(trimmed, strategy: HTTP.date) {
                return clampedRetry(date.timeIntervalSince(now))
            }
        }
        if let resetAfter = response.value(forHTTPHeaderField: "X-RateLimit-Reset-After"),
           let seconds = Double(resetAfter.trimmingCharacters(in: .whitespacesAndNewlines)),
           seconds.isFinite
        {
            return clampedRetry(seconds)
        }
        if let seconds = (try? JSON(data: body))?["retry_after"].double, seconds.isFinite {
            return clampedRetry(seconds)
        }
        return defaultRateLimit
    }

    private static func clampedRetry(_ seconds: Double) -> Duration {
        let clamped = min(max(seconds, minRateLimitSeconds), maxRateLimitSeconds)
        return .milliseconds(Int((clamped * 1000).rounded()))
    }

    private static func externalAssetRequest(url: URL, accessToken: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(DiscordFingerprint.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(DiscordFingerprint.current.superPropertiesBase64, forHTTPHeaderField: "X-Super-Properties")
        return request
    }

    private static func perform(_ request: URLRequest, session: URLSession = HTTP.api) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request, delegate: NoRedirects.shared)
            guard let http = response as? HTTPURLResponse else {
                throw YTMError(.network, String(localized: "Discord's answer couldn't be read."))
            }
            return (data, http)
        } catch let error as URLError {
            throw HTTP.surfaced(error)
        }
    }
}

/// Bounded external-asset cache that deduplicates concurrent lookups and cools down on errors
actor DiscordAssetCache {
    static let maxEntries = 128
    static let initialFailureCooldown: Duration = .seconds(30)
    static let maxFailureCooldown: Duration = .seconds(30 * 60)

    private struct FailureBackoff {
        var until: ContinuousClock.Instant
        var wait: Duration
    }

    private struct InFlight {
        let id: UInt64
        let task: Task<DiscordAPI.AssetLookupResult, Never>
        var waiters: Int
    }

    private let maxEntries: Int
    private let initialCooldown: Duration
    private let maxCooldown: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let fetcher: @Sendable (String, String) async -> DiscordAPI.AssetLookupResult

    private var entries: [String: String] = [:]
    private var order: [String] = []
    private var inFlight: [String: InFlight] = [:]
    private var nextFlightID: UInt64 = 0
    private var failures: [String: FailureBackoff] = [:]
    private var rateLimitedUntil: ContinuousClock.Instant?

    init(
        maxEntries: Int = DiscordAssetCache.maxEntries,
        initialCooldown: Duration = DiscordAssetCache.initialFailureCooldown,
        maxCooldown: Duration = DiscordAssetCache.maxFailureCooldown,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        fetcher: @escaping @Sendable (String, String) async -> DiscordAPI.AssetLookupResult = { url, accessToken in
            await DiscordAPI.resolveExternalAsset(url: url, accessToken: accessToken)
        }
    ) {
        self.maxEntries = max(maxEntries, 1)
        self.initialCooldown = initialCooldown
        self.maxCooldown = maxCooldown
        self.now = now
        self.fetcher = fetcher
    }

    var count: Int { entries.count }
    var failureCount: Int { failures.count }

    func cached(for url: String) -> String? {
        guard let value = entries[url] else { return nil }
        touch(url)
        return value
    }

    func resolve(url: String, accessToken: String) async -> DiscordAPI.AssetLookupResult {
        if let hit = cached(for: url) { return .resolved(hit) }
        let currentTime = now()
        if let rateLimitedUntil, currentTime < rateLimitedUntil {
            return .rateLimited(retryAfter: rateLimitedUntil - currentTime)
        }
        if let backoff = failures[url], currentTime < backoff.until {
            return .failed
        }
        if Task.isCancelled { return .failed }

        let flightID: UInt64
        let task: Task<DiscordAPI.AssetLookupResult, Never>
        if var existing = inFlight[url] {
            existing.waiters += 1
            inFlight[url] = existing
            flightID = existing.id
            task = existing.task
        } else {
            nextFlightID &+= 1
            flightID = nextFlightID
            let created = Task {
                await fetcher(url, accessToken)
            }
            inFlight[url] = InFlight(id: flightID, task: created, waiters: 1)
            task = created
        }

        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { [weak self] in await self?.cancelWaiter(for: url, id: flightID) }
        }
        if let current = inFlight[url], current.id == flightID {
            inFlight[url] = nil
            if !task.isCancelled {
                record(result, for: url)
            }
        }
        return result
    }

    func clear() {
        for flight in inFlight.values { flight.task.cancel() }
        inFlight.removeAll()
        entries.removeAll()
        order.removeAll()
        failures.removeAll()
        rateLimitedUntil = nil
    }

    private func cancelWaiter(for url: String, id: UInt64) {
        guard var current = inFlight[url], current.id == id else { return }
        current.waiters -= 1
        if current.waiters <= 0 {
            inFlight[url] = nil
            current.task.cancel()
        } else {
            inFlight[url] = current
        }
    }

    private func record(_ result: DiscordAPI.AssetLookupResult, for url: String) {
        let currentTime = now()
        switch result {
        case .resolved(let asset):
            failures[url] = nil
            store(asset, for: url)
        case .rateLimited(let retryAfter):
            let clamped = min(max(retryAfter, .zero), maxCooldown)
            let until = currentTime + clamped
            if let existing = rateLimitedUntil {
                rateLimitedUntil = max(existing, until)
            } else {
                rateLimitedUntil = until
            }
        case .failed:
            let nextWait: Duration = if let previous = failures[url] {
                min(previous.wait * 2, maxCooldown)
            } else {
                initialCooldown
            }
            failures[url] = FailureBackoff(until: currentTime + nextWait, wait: nextWait)
            if failures.count > maxEntries {
                failures = failures.filter { $0.value.until > currentTime }
                if failures.count > maxEntries {
                    let excess = failures.count - maxEntries
                    let evict = failures.sorted { $0.value.until < $1.value.until }.prefix(excess)
                    for (key, _) in evict { failures[key] = nil }
                }
            }
        case .unauthorized:
            break
        }
    }

    private func store(_ asset: String, for url: String) {
        entries[url] = asset
        touch(url)
        while order.count > maxEntries {
            let evicted = order.removeFirst()
            entries[evicted] = nil
        }
    }

    private func touch(_ url: String) {
        if let index = order.firstIndex(of: url) {
            order.remove(at: index)
        }
        order.append(url)
    }
}
