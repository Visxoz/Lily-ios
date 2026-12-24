import Foundation
import Synchronization
import Testing
@testable import YTMCore

private final class FakeOAuthURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest, String) -> (status: Int, headers: [String: String], body: Data)

    static let handler = Mutex<Handler?>(nil)

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let handler = Self.handler.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let bodyText = String(decoding: requestBody(of: request), as: UTF8.self)
        let reply = handler(request, bodyText)
        guard let response = HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct DiscordOAuthTests {
    private func stubSession() -> URLSession { ephemeralStubSession(for: FakeOAuthURLProtocol.self) }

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
        let session = stubSession()
        defer { FakeOAuthURLProtocol.handler.withLock { $0 = nil } }

        let lastBody = Mutex("")
        let lastContentType = Mutex<String?>(nil)
        FakeOAuthURLProtocol.handler.withLock {
            $0 = { request, body in
                lastBody.withLock { $0 = body }
                lastContentType.withLock { $0 = request.value(forHTTPHeaderField: "Content-Type") }
                return (200, [:], Data(#"{"access_token":"acc.1","refresh_token":"ref.1","expires_in":604800}"#.utf8))
            }
        }
        let exchanged = try await DiscordOAuth.exchange(
            code: "code.1", verifier: "ver.1", redirectURI: DiscordPresenceService.redirectURI, session: session
        )
        #expect(exchanged == DiscordTokenResponse(accessToken: "acc.1", refreshToken: "ref.1", expiresIn: 604_800))
        #expect(lastContentType.withLock { $0 } == "application/x-www-form-urlencoded")
        let exchangeParams = PremiumResolver.formFields(lastBody.withLock { $0 })
        #expect(exchangeParams["client_id"] == "1580443928241504298")
        #expect(exchangeParams["grant_type"] == "authorization_code")
        #expect(exchangeParams["code"] == "code.1")
        #expect(exchangeParams["redirect_uri"] == "lily-auth://discord/callback")
        #expect(exchangeParams["code_verifier"] == "ver.1")

        FakeOAuthURLProtocol.handler.withLock {
            $0 = { _, body in
                lastBody.withLock { $0 = body }
                return (200, [:], Data(#"{"access_token":"acc.2","refresh_token":"ref.2","expires_in":604800}"#.utf8))
            }
        }
        let refreshed = try await DiscordOAuth.refresh(refreshToken: "ref.1", session: session)
        #expect(refreshed == DiscordTokenResponse(accessToken: "acc.2", refreshToken: "ref.2", expiresIn: 604_800))
        let refreshParams = PremiumResolver.formFields(lastBody.withLock { $0 })
        #expect(refreshParams["client_id"] == "1580443928241504298")
        #expect(refreshParams["grant_type"] == "refresh_token")
        #expect(refreshParams["refresh_token"] == "ref.1")

        for status in [400, 401] {
            FakeOAuthURLProtocol.handler.withLock {
                $0 = { _, _ in (status, [:], Data(#"{"error":"invalid_grant"}"#.utf8)) }
            }
            await #expect(throws: DiscordOAuthError.invalidGrant) {
                try await DiscordOAuth.refresh(refreshToken: "stale.ref", session: session)
            }
        }

        // 429 parses Retry-After header and JSON retry_after body
        FakeOAuthURLProtocol.handler.withLock {
            $0 = { _, _ in (429, [:], Data(#"{"retry_after":30}"#.utf8)) }
        }
        await #expect(throws: DiscordOAuthError.rateLimited(.seconds(30))) {
            try await DiscordOAuth.refresh(refreshToken: "ref.1", session: session)
        }
        FakeOAuthURLProtocol.handler.withLock {
            $0 = { _, _ in (429, ["Retry-After": "45"], Data(#"{}"#.utf8)) }
        }
        await #expect(throws: DiscordOAuthError.rateLimited(.seconds(45))) {
            try await DiscordOAuth.refresh(refreshToken: "ref.1", session: session)
        }

        FakeOAuthURLProtocol.handler.withLock {
            $0 = { _, _ in (500, [:], Data(#"{}"#.utf8)) }
        }
        do {
            _ = try await DiscordOAuth.refresh(refreshToken: "ref.1", session: session)
            Issue.record("Expected network error on 500")
        } catch DiscordOAuthError.network {}

        // Best-effort revoke posts form body and ignores errors
        let revokePath = Mutex<String?>(nil)
        FakeOAuthURLProtocol.handler.withLock {
            $0 = { request, body in
                revokePath.withLock { $0 = request.url?.path() }
                lastBody.withLock { $0 = body }
                return (503, [:], Data())
            }
        }
        await DiscordOAuth.revoke(token: "ref.2", session: session)
        #expect(revokePath.withLock { $0 } == "/api/v10/oauth2/token/revoke")
        let revokeParams = PremiumResolver.formFields(lastBody.withLock { $0 })
        #expect(revokeParams["client_id"] == "1580443928241504298")
        #expect(revokeParams["token"] == "ref.2")
        #expect(revokeParams["token_type_hint"] == nil)
    }

    @Test func rejectsUnsafeRefreshTokensInResponsesAndRequests() async throws {
        let session = stubSession()
        defer { FakeOAuthURLProtocol.handler.withLock { $0 = nil } }

        for badRefresh in ["bad\\r\\ntok", "   "] {
            FakeOAuthURLProtocol.handler.withLock {
                $0 = { _, _ in
                    (200, [:], Data("{\"access_token\":\"acc.1\",\"refresh_token\":\"\(badRefresh)\",\"expires_in\":604800}".utf8))
                }
            }
            do {
                _ = try await DiscordOAuth.refresh(refreshToken: "ref.1", session: session)
                Issue.record("Expected unsafe refresh_token in response to be rejected")
            } catch DiscordOAuthError.network {}
        }

        let networkCalls = Mutex(0)
        FakeOAuthURLProtocol.handler.withLock {
            $0 = { _, _ in
                networkCalls.withLock { $0 += 1 }
                return (200, [:], Data(#"{}"#.utf8))
            }
        }
        await #expect(throws: DiscordOAuthError.invalidGrant) {
            try await DiscordOAuth.refresh(refreshToken: "bad tok", session: session)
        }
        await DiscordOAuth.revoke(token: "bad\rtok", session: session)
        #expect(networkCalls.withLock { $0 } == 0)
    }
}
