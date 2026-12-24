import Foundation

enum DiscordAPI {
    /// Discord's documented format for API clients, naming Lily itself rather than any Discord client
    static let userAgent: String = if let page = AppRelease.page, let version = AppRelease.version {
        "DiscordBot (\(page.absoluteString), \(version))"
    } else {
        DiscordActivity.defaultName
    }

    enum AssetLookup: Equatable, Sendable {
        case resolved(String)
        case unauthorised
        case rateLimited(Duration)
        /// 403, Discord declining this client rather than this one image
        case refused
        /// A definite answer that this URL has no usable key, such as another 4xx or a bad path
        case unusable
        /// Transport or server trouble worth trying again later
        case failed
    }

    private static let meURL = URL(string: "https://discord.com/api/v10/users/@me")
    private static let assetsURL = URL(string: "https://discord.com/api/v9/applications/\(DiscordPresenceService.applicationID)/external-assets")
    private static let defaultRateLimit: Duration = .seconds(60)

    private struct ExternalAssetRequest: Encodable {
        let urls: [String]
    }

    private struct ExternalAssetEntry: Decodable {
        let path: String?

        private enum CodingKeys: String, CodingKey {
            case path = "external_asset_path"
        }
    }

    static func request(_ url: URL, token: String? = nil, timeout: TimeInterval = 15) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.assumesHTTP3Capable = true
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    @concurrent
    static func fetchCurrentUser(accessToken: String, session: URLSession = HTTP.api) async throws -> DiscordUser {
        guard DiscordOAuth.isSafeToken(accessToken) else {
            throw YTMError(.refused, String(localized: "Discord didn't accept that sign-in."))
        }
        guard let url = meURL else { throw YTMError.blocked }
        let (data, http) = try await perform(request(url, token: accessToken), session: session)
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

    /// Asks Discord to proxy one artwork URL, sending only the user's token and Lily's own User-Agent
    @concurrent
    static func lookUpExternalAsset(url: String, accessToken: String, session: URLSession = HTTP.api) async -> AssetLookup {
        guard DiscordOAuth.isSafeToken(accessToken), let endpoint = assetsURL,
              let body = try? JSONEncoder().encode(ExternalAssetRequest(urls: [url]))
        else { return .failed }
        var request = Self.request(endpoint, token: accessToken)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (data, http) = try? await HTTP.unredirected(request, session: session) else { return .failed }
        switch http.statusCode {
        case 200..<300:
            let path = (try? JSONDecoder().decode([ExternalAssetEntry].self, from: data))?.first?.path
            return path.flatMap(DiscordActivity.assetKey).map(AssetLookup.resolved) ?? .unusable
        case 401:
            return .unauthorised
        case 403:
            return .refused
        case 429:
            return .rateLimited(parseRetryAfter(response: http, body: data))
        case 408, 409, 425:
            // Timeout, conflict and too-early say nothing about the image, so they are retried
            return .failed
        case 400..<500:
            return .unusable
        default:
            return .failed
        }
    }

    static func parseRetryAfter(response: HTTPURLResponse, body: Data, now: Date = .now) -> Duration {
        let seconds = HTTP.retryAfterSeconds(in: response, orReset: "X-RateLimit-Reset-After", now: now)
            ?? (try? JSON(data: body))?["retry_after"].double
        guard let seconds, seconds.isFinite else { return defaultRateLimit }
        return HTTP.wait(seconds, within: 5...1800)
    }

    private static func perform(_ request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await HTTP.unredirected(request, session: session)
        } catch let error as URLError {
            throw HTTP.surfaced(error)
        }
    }
}

/// Resolved artwork keys and when to stop asking, isolated by the presence actor so applies never await it
struct DiscordAssetCache {
    static let failureCooldown: Duration = .seconds(60)
    static let entryTTL: TimeInterval = 7 * 24 * 60 * 60
    static let limit = 256

    /// What a frame may carry for some art, its key, text alone when Discord won't proxy it, or nothing yet
    enum Artwork: Equatable {
        case key(String)
        case textOnly
        case unknown
    }

    struct Entry: Equatable, Sendable {
        let key: String?
        let storedAt: Date
    }

    struct PersistedEntry: Codable, Equatable, Sendable {
        let url: String
        let key: String?
        let storedAt: Date
    }

    struct Persisted: Codable, Equatable, Sendable {
        let accountID: String?
        let entries: [PersistedEntry]
    }

    /// A nil key marks art Discord definitely can't proxy, so it is never asked about again until TTL
    private var keys = LRUCache<String, Entry>(limit: limit)
    /// One refusal means Discord declines this client, so asking again per song only spends requests
    private(set) var refused = false
    /// Token rotations churn the Keychain and risk invalid_grant, so lookups get one successful one per session
    var usedRefresh = false
    private var coolingUntil: ContinuousClock.Instant?
    private var cooldownIsRateLimit = false
    private var cooldownSocketID: UInt64?

    mutating func artwork(for url: String, now: Date = .now) -> Artwork {
        guard let entry = keys.value(for: url) else { return refused ? .textOnly : .unknown }
        guard Self.isFresh(entry.storedAt, now: now) else {
            keys.remove(url)
            return refused ? .textOnly : .unknown
        }
        return entry.key.map(Artwork.key) ?? .textOnly
    }

    /// When the next lookup may start, or nil if it may start now
    func cooldownEnd(at now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        coolingUntil.flatMap { $0 > now ? $0 : nil }
    }

    /// Drops a transient failure cooldown carried over from an earlier connection while keeping rate limits
    mutating func clearFailureCooldown(forSocket socketID: UInt64) {
        guard !cooldownIsRateLimit, cooldownSocketID != socketID else { return }
        coolingUntil = nil
        cooldownSocketID = nil
    }

    /// Returns true when the cached key map changed and should be persisted to disk
    @discardableResult
    mutating func record(
        _ result: DiscordAPI.AssetLookup, for url: String, at now: ContinuousClock.Instant, wallNow: Date = .now,
        socketID: UInt64? = nil
    ) -> Bool {
        switch result {
        case .resolved(let key):
            keys.set(Entry(key: key, storedAt: wallNow), for: url)
            return true
        case .unusable:
            keys.set(Entry(key: nil, storedAt: wallNow), for: url)
            return true
        case .unauthorised:
            refuse(status: 401)
            return false
        case .refused:
            refuse(status: 403)
            return false
        case .rateLimited(let wait):
            coolingUntil = now + wait
            cooldownIsRateLimit = true
            cooldownSocketID = socketID
            return false
        case .failed:
            coolingUntil = now + Self.failureCooldown
            cooldownIsRateLimit = false
            cooldownSocketID = socketID
            return false
        }
    }

    func persisted(for accountID: String?, now: Date = .now) -> Persisted {
        var entries: [PersistedEntry] = []
        entries.reserveCapacity(keys.count)
        keys.forEach { url, entry in
            guard Self.isFresh(entry.storedAt, now: now) else { return }
            entries.append(PersistedEntry(url: url, key: entry.key, storedAt: entry.storedAt))
        }
        return Persisted(accountID: accountID, entries: entries)
    }

    mutating func load(_ persisted: Persisted, for accountID: String?, now: Date = .now) {
        guard persisted.accountID == accountID else { return }
        for item in persisted.entries.suffix(Self.limit) {
            guard Self.isFresh(item.storedAt, now: now) else { continue }
            if let key = item.key, !Self.isValidStoredKey(key) { continue }
            keys.set(Entry(key: item.key, storedAt: item.storedAt), for: item.url)
        }
    }

    private static func isFresh(_ storedAt: Date, now: Date) -> Bool {
        (0..<entryTTL).contains(now.timeIntervalSince(storedAt))
    }

    private static func isValidStoredKey(_ key: String) -> Bool {
        guard key.hasPrefix("mp:") else { return false }
        return DiscordActivity.assetKey(String(key.dropFirst(3))) == key
    }

    private mutating func refuse(status: Int) {
        if !refused { DiscordPresenceService.log.warning("Discord refused the artwork lookup (HTTP \(status)), sending presence without images") }
        refused = true
    }
}
