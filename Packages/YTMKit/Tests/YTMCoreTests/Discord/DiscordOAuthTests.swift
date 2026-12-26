import Foundation
import Testing
@testable import YTMCore

@Suite(.serialized) struct DiscordOAuthTests: StubbedSuite {
    static let stub = StubLog()
    private let session = StubServer<DiscordOAuthTests>.session

    private func reset(_ status: Int, _ body: String = "{}", headers: [String: String] = [:]) {
        Self.stub.reset([.init(status: status, headers: headers, body: Data(body.utf8))])
    }

    private func sent() throws -> (request: URLRequest, fields: [String: String]) {
        let request = try #require(Self.stub.seenRequests.withLock(\.self).first)
        return (request, PremiumResolver.formFields(String(decoding: request.httpBody ?? Data(), as: UTF8.self)))
    }

    @Test func generatesRFC7636PKCEAndAuthorizeURL() throws {
        let (req1, ch1) = try DiscordOAuth.makeAuthorizeRequest()
        let (_, ch2) = try DiscordOAuth.makeAuthorizeRequest()

        #expect(req1.callbackScheme == "lily-auth")
        #expect(req1.state == ch1.state)
        #expect(ch1.redirectURI == "lily-auth://discord/callback")
        #expect(ch1.verifier != ch2.verifier)
        #expect(ch1.state != ch2.state)

        // 64 bytes base64url is 86 chars, 16 bytes base64url is 22 chars, with no +, / or =
        #expect(ch1.verifier.count == 86)
        #expect(ch1.state.count == 22)
        for token in [ch1.verifier, ch1.state] {
            #expect(!token.contains("+"))
            #expect(!token.contains("/"))
            #expect(!token.contains("="))
        }

        let components = try #require(URLComponents(url: req1.authorizeURL, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.host == "discord.com")
        #expect(components.path == "/oauth2/authorize")
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["client_id"] == "1580443928241504298")
        #expect(query["response_type"] == "code")
        #expect(query["redirect_uri"] == "lily-auth://discord/callback")
        #expect(query["scope"] == "openid sdk.social_layer_presence")
        #expect(query["state"] == ch1.state)
        #expect(query["code_challenge_method"] == "S256")
        #expect(query["code_challenge"] == DiscordOAuth.codeChallenge(for: ch1.verifier))
        // The pair published in RFC 7636 appendix B
        #expect(
            DiscordOAuth.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        )
    }

    @Test func parsesAndValidatesOAuthCallbacks() throws {
        let challenge = DiscordOAuthChallenge(
            verifier: "verifier-value",
            state: "expected-state-123",
            redirectURI: DiscordPresenceService.redirectURI
        )

        let valid = try #require(URL(string: "lily-auth://discord/callback?code=abc123&state=expected-state-123"))
        #expect(try DiscordOAuth.parseCallback(valid, expected: challenge) == "abc123")

        let denied = try #require(URL(string: "lily-auth://discord/callback?error=access_denied&error_description=User+cancelled"))
        #expect(throws: DiscordOAuthError.accessDenied) {
            try DiscordOAuth.parseCallback(denied, expected: challenge)
        }
    }

    @Test func rejectsHardenedCallbackEdgeCases() throws {
        let challenge = DiscordOAuthChallenge(
            verifier: "verifier-value",
            state: "expected-state-123",
            redirectURI: DiscordPresenceService.redirectURI
        )

        let stateMismatchURLs = [
            "https://discord/callback?code=abc123&state=expected-state-123",
            "lily-auth://evil/callback?code=abc123&state=expected-state-123",
            "lily-auth://discord/other?code=abc123&state=expected-state-123",
            "lily-auth://discord/callback?code=abc123&state=wrong-state",
            "lily-auth://discord/callback?code=abc123",
            "lily-auth://discord/callback?code=a&code=b&state=expected-state-123",
            "lily-auth://discord/callback?code=abc123&state=expected-state-123&state=other",
            "lily-auth://discord/callback?error=&error=access_denied&state=expected-state-123",
            "lily-auth://discord/callback?code=abc123&state=%20expected-state-123%20",
            "lily-auth://user:pass@discord/callback?code=abc123&state=expected-state-123",
            "lily-auth://discord:8443/callback?code=abc123&state=expected-state-123",
            "lily-auth://discord/callback?error=access_denied&state=wrong-state",
        ]
        for raw in stateMismatchURLs {
            let url = try #require(URL(string: raw))
            #expect(throws: DiscordOAuthError.stateMismatch) {
                try DiscordOAuth.parseCallback(url, expected: challenge)
            }
        }

        for raw in [
            "lily-auth://discord/callback?state=expected-state-123",
            "lily-auth://discord/callback?code=%0D%0Aabc123%0A&state=expected-state-123",
            "lily-auth://discord/callback?code=%20abc123%20&state=expected-state-123",
        ] {
            let url = try #require(URL(string: raw))
            do {
                _ = try DiscordOAuth.parseCallback(url, expected: challenge)
                Issue.record("Expected a missing or unsafe code to be rejected: \(raw)")
            } catch DiscordOAuthError.network {}
        }

        let phishingError = try #require(
            URL(string: "lily-auth://discord/callback?error=server_error&error_description=Phishing+prompt&state=expected-state-123")
        )
        do {
            _ = try DiscordOAuth.parseCallback(phishingError, expected: challenge)
            Issue.record("Expected server_error to fail")
        } catch DiscordOAuthError.network(let message) {
            #expect(!message.contains("Phishing"))
            #expect(!message.contains("server_error"))
        }

        let customChallenge = DiscordOAuthChallenge(
            verifier: "verifier-value", state: "custom-state", redirectURI: "custom-app://oauth/done"
        )
        let customValid = try #require(URL(string: "custom-app://oauth/done?code=ok123&state=custom-state"))
        #expect(try DiscordOAuth.parseCallback(customValid, expected: customChallenge) == "ok123")
    }

    @Test func exchangesRefreshesAndRevokesTokens() async throws {
        reset(200, #"{"access_token":"acc.1","refresh_token":"ref.1","expires_in":604800}"#)
        let exchanged = try await DiscordOAuth.exchange(
            code: "code.1", verifier: "ver.1", redirectURI: DiscordPresenceService.redirectURI, session: session
        )
        #expect(exchanged == DiscordTokenResponse(accessToken: "acc.1", refreshToken: "ref.1", expiresIn: 604_800))
        let (exchange, exchangeParams) = try sent()
        #expect(exchange.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        #expect(exchangeParams["client_id"] == "1580443928241504298")
        #expect(exchangeParams["grant_type"] == "authorization_code")
        #expect(exchangeParams["code"] == "code.1")
        #expect(exchangeParams["redirect_uri"] == "lily-auth://discord/callback")
        #expect(exchangeParams["code_verifier"] == "ver.1")

        reset(200, #"{"access_token":"acc.2","refresh_token":"ref.2","expires_in":604800}"#)
        let refreshed = try await DiscordOAuth.refresh(refreshToken: "ref.1", session: session)
        #expect(refreshed == DiscordTokenResponse(accessToken: "acc.2", refreshToken: "ref.2", expiresIn: 604_800))
        let refreshParams = try sent().fields
        #expect(refreshParams["client_id"] == "1580443928241504298")
        #expect(refreshParams["grant_type"] == "refresh_token")
        #expect(refreshParams["refresh_token"] == "ref.1")

        for status in [400, 401] {
            reset(status, #"{"error":"invalid_grant"}"#)
            await #expect(throws: DiscordOAuthError.invalidGrant) {
                try await DiscordOAuth.refresh(refreshToken: "stale.ref", session: session)
            }
        }

        // 429 parses Retry-After header and JSON retry_after body
        reset(429, #"{"retry_after":30}"#)
        await #expect(throws: DiscordOAuthError.rateLimited(.seconds(30))) {
            try await DiscordOAuth.refresh(refreshToken: "ref.1", session: session)
        }
        reset(429, headers: ["Retry-After": "45"])
        await #expect(throws: DiscordOAuthError.rateLimited(.seconds(45))) {
            try await DiscordOAuth.refresh(refreshToken: "ref.1", session: session)
        }

        reset(500)
        do {
            _ = try await DiscordOAuth.refresh(refreshToken: "ref.1", session: session)
            Issue.record("Expected network error on 500")
        } catch DiscordOAuthError.network {}

        // Best-effort revoke posts form body and ignores errors
        reset(503, "")
        await DiscordOAuth.revoke(token: "ref.2", session: session)
        let (revoke, revokeParams) = try sent()
        #expect(revoke.url?.path() == "/api/v10/oauth2/token/revoke")
        #expect(revokeParams["client_id"] == "1580443928241504298")
        #expect(revokeParams["token"] == "ref.2")
        #expect(revokeParams["token_type_hint"] == nil)
    }

    @Test func rejectsUnsafeRefreshTokensInResponsesAndRequests() async throws {
        for badRefresh in ["bad\\r\\ntok", "   "] {
            reset(200, "{\"access_token\":\"acc.1\",\"refresh_token\":\"\(badRefresh)\",\"expires_in\":604800}")
            do {
                _ = try await DiscordOAuth.refresh(refreshToken: "ref.1", session: session)
                Issue.record("Expected unsafe refresh_token in response to be rejected")
            } catch DiscordOAuthError.network {}
        }

        reset(200)
        await #expect(throws: DiscordOAuthError.invalidGrant) {
            try await DiscordOAuth.refresh(refreshToken: "bad tok", session: session)
        }
        await DiscordOAuth.revoke(token: "bad\rtok", session: session)
        #expect(Self.stub.seenRequests.withLock(\.self).isEmpty)
    }
}
