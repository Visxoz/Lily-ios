import CryptoKit
import Foundation
import Security

public struct DiscordOAuthRequest: Equatable, Sendable {
    public let authorizeURL: URL
    public let callbackScheme: String
    public let state: String
}

struct DiscordOAuthChallenge: Equatable, Sendable {
    let verifier: String
    let state: String
    let redirectURI: String
}

struct DiscordTokenResponse: Equatable, Sendable {
    let accessToken: String
    let refreshToken: String
    let expiresIn: Int
}

enum DiscordOAuthError: Error, Equatable, Sendable {
    case invalidGrant
    case stateMismatch
    case accessDenied
    case network(String)
    case rateLimited(Duration)
}

enum DiscordOAuth {
    static let authorizeEndpoint = "https://discord.com/oauth2/authorize"
    static let tokenEndpoint = URL(string: "https://discord.com/api/v10/oauth2/token")
    static let revokeEndpoint = URL(string: "https://discord.com/api/v10/oauth2/token/revoke")
    static let scopes = "openid sdk.social_layer_presence"

    private struct TokenPayload: Decodable {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: Int?

        private enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
        }
    }

    static func makeAuthorizeRequest(
        applicationID: String = DiscordPresenceService.applicationID,
        redirectURI: String = DiscordPresenceService.redirectURI,
        callbackScheme: String = DiscordPresenceService.callbackScheme
    ) throws -> (DiscordOAuthRequest, DiscordOAuthChallenge) {
        let verifier = try randomBase64URL(byteCount: 64)
        let state = try randomBase64URL(byteCount: 16)
        let challenge = codeChallenge(for: verifier)
        guard var components = URLComponents(string: authorizeEndpoint) else {
            throw DiscordOAuthError.network(String(localized: "Discord's sign-in address couldn't be read."))
        }
        components.queryItems = [
            URLQueryItem(name: "client_id", value: applicationID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge),
        ]
        guard let url = components.url, HTTP.isAllowed(url) else {
            throw YTMError.blocked
        }
        return (
            DiscordOAuthRequest(authorizeURL: url, callbackScheme: callbackScheme, state: state),
            DiscordOAuthChallenge(verifier: verifier, state: state, redirectURI: redirectURI)
        )
    }

    static func parseCallback(_ url: URL, expected: DiscordOAuthChallenge) throws -> String {
        guard url.user == nil,
              url.password == nil,
              url.port == nil,
              let expectedRedirect = URL(string: expected.redirectURI),
              let expectedScheme = expectedRedirect.scheme?.lowercased(),
              !expectedScheme.isEmpty,
              let expectedHost = expectedRedirect.host()?.lowercased(),
              !expectedHost.isEmpty,
              !expectedRedirect.path().isEmpty,
              url.scheme?.lowercased() == expectedScheme,
              url.host()?.lowercased() == expectedHost,
              url.path() == expectedRedirect.path()
        else {
            throw DiscordOAuthError.stateMismatch
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let errorValue = try uniqueValue("error", in: items)
        let state = try uniqueValue("state", in: items)
        let code = try uniqueValue("code", in: items)
        if let errorValue {
            if let state, !constantTimeEqual(state, expected.state) {
                throw DiscordOAuthError.stateMismatch
            }
            if errorValue == "access_denied" {
                throw DiscordOAuthError.accessDenied
            }
            throw DiscordOAuthError.network(String(localized: "Discord couldn't complete sign-in."))
        }
        guard let state, !state.isEmpty, constantTimeEqual(state, expected.state) else {
            throw DiscordOAuthError.stateMismatch
        }
        guard let code, isSafeToken(code) else {
            throw DiscordOAuthError.network(String(localized: "Discord's sign-in response was missing a code."))
        }
        return code
    }

    @concurrent
    static func exchange(
        code: String,
        verifier: String,
        redirectURI: String,
        applicationID: String = DiscordPresenceService.applicationID,
        session: URLSession = HTTP.api
    ) async throws -> DiscordTokenResponse {
        try await requestTokens(
            params: [
                ("client_id", applicationID),
                ("grant_type", "authorization_code"),
                ("code", code),
                ("redirect_uri", redirectURI),
                ("code_verifier", verifier),
            ],
            session: session
        )
    }

    @concurrent
    static func refresh(
        refreshToken: String,
        applicationID: String = DiscordPresenceService.applicationID,
        session: URLSession = HTTP.api
    ) async throws -> DiscordTokenResponse {
        guard isSafeToken(refreshToken) else { throw DiscordOAuthError.invalidGrant }
        return try await requestTokens(
            params: [
                ("client_id", applicationID),
                ("grant_type", "refresh_token"),
                ("refresh_token", refreshToken),
            ],
            session: session
        )
    }

    /// Best-effort revocation with a short timeout so sign-out never hangs offline
    @concurrent
    static func revoke(
        token: String,
        applicationID: String = DiscordPresenceService.applicationID,
        session: URLSession = HTTP.api
    ) async {
        guard isSafeToken(token), let url = revokeEndpoint, HTTP.isAllowed(url) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = HTTP.formEncoded([
            ("client_id", applicationID),
            ("token", token),
            ("token_type_hint", "refresh_token"),
        ])
        _ = try? await session.data(for: request, delegate: NoRedirects.shared)
    }

    static func codeChallenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacing("+", with: "-")
            .replacing("/", with: "_")
            .replacing("=", with: "")
    }

    static func isSafeToken(_ token: String) -> Bool {
        !token.isEmpty && token.allSatisfy { (0x21...0x7E).contains($0.asciiValue ?? 0) }
    }

    private static func requestTokens(
        params: [(name: String, value: String)], session: URLSession
    ) async throws -> DiscordTokenResponse {
        guard let url = tokenEndpoint, HTTP.isAllowed(url) else {
            throw DiscordOAuthError.network(String(localized: "Discord's sign-in address couldn't be read."))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = HTTP.formEncoded(params)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: NoRedirects.shared)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw DiscordOAuthError.network(YTMError(error).message)
        } catch {
            throw DiscordOAuthError.network(String(localized: "Couldn't reach Discord."))
        }
        guard let http = response as? HTTPURLResponse else {
            throw DiscordOAuthError.network(String(localized: "Discord's answer couldn't be read."))
        }
        switch http.statusCode {
        case 200..<300:
            guard let payload = try? JSONDecoder().decode(TokenPayload.self, from: data),
                  isSafeToken(payload.accessToken)
            else {
                throw DiscordOAuthError.network(String(localized: "Discord's answer couldn't be read."))
            }
            if let refreshToken = payload.refreshToken, !refreshToken.isEmpty, !isSafeToken(refreshToken) {
                throw DiscordOAuthError.network(String(localized: "Discord's answer couldn't be read."))
            }
            return DiscordTokenResponse(
                accessToken: payload.accessToken,
                refreshToken: payload.refreshToken ?? "",
                expiresIn: payload.expiresIn ?? 0
            )
        case 400, 401:
            if (try? JSON(data: data))?["error"].string == "invalid_grant" {
                throw DiscordOAuthError.invalidGrant
            }
            throw DiscordOAuthError.network(String(localized: "Discord couldn't complete sign-in."))
        case 429:
            throw DiscordOAuthError.rateLimited(DiscordAPI.parseRetryAfter(response: http, body: data))
        default:
            throw DiscordOAuthError.network(YTMError(status: http.statusCode).message)
        }
    }

    private static func randomBase64URL(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) == errSecSuccess else {
            throw DiscordOAuthError.network(String(localized: "Couldn't start Discord sign-in."))
        }
        return base64URL(Data(bytes))
    }

    private static func uniqueValue(_ name: String, in items: [URLQueryItem]) throws -> String? {
        let matches = items.filter { $0.name == name }
        guard matches.count <= 1 else { throw DiscordOAuthError.stateMismatch }
        guard let match = matches.first else { return nil }
        return match.value ?? ""
    }

    /// Constant-time comparison avoids leaking OAuth state bytes over timing
    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        var diff: UInt8 = 0
        for index in left.indices {
            diff |= left[index] ^ right[index]
        }
        return diff == 0
    }
}
