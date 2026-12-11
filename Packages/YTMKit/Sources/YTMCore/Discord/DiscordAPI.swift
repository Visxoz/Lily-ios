import Foundation

enum DiscordAPI {
    /// Discord's documented format for API clients, naming Lily itself rather than any Discord client
    static let userAgent: String = if let page = AppRelease.page, let version = AppRelease.version {
        "DiscordBot (\(page.absoluteString), \(version))"
    } else {
        DiscordActivity.defaultName
    }

    private static let meURL = URL(string: "https://discord.com/api/v10/users/@me")
    private static let defaultRateLimit: Duration = .seconds(60)
    private static let minRateLimitSeconds = 5.0
    private static let maxRateLimitSeconds = 1800.0

    @concurrent
    static func fetchCurrentUser(accessToken: String, session: URLSession = HTTP.api) async throws -> DiscordUser {
        guard DiscordOAuth.isSafeToken(accessToken) else {
            throw YTMError(.refused, String(localized: "Discord didn't accept that sign-in."))
        }
        guard let url = meURL, HTTP.isAllowed(url) else { throw YTMError.blocked }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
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

    private static func perform(_ request: URLRequest, session: URLSession = HTTP.api) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await HTTP.unredirected(request, session: session)
        } catch let error as URLError {
            throw HTTP.surfaced(error)
        }
    }
}
