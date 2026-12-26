import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct DiscordPresenceServiceOAuthTests {
    /// A service on fakes that never reaches Discord, `saved` reading back the session it last stored
    private func makeService(
        session: DiscordPresenceService.Session,
        refreshOAuth: @escaping @Sendable (String) async throws -> DiscordTokenResponse,
        now: @escaping @Sendable () -> Date = { .now }
    ) -> (
        service: DiscordPresenceService,
        saved: @Sendable () -> DiscordPresenceService.Session?,
        factory: DiscordTestHarness.FakeSocketFactory,
        watcher: DiscordTestHarness.FakeNetworkWatcher
    ) {
        let saved = Mutex<DiscordPresenceService.Session?>(session)
        let factory = DiscordTestHarness.FakeSocketFactory()
        let watcher = DiscordTestHarness.FakeNetworkWatcher()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: watcher,
            refreshOAuth: refreshOAuth,
            revokeOAuth: { _ in },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            now: now,
            config: DiscordTestHarness.fastConfig()
        )
        return (service, { saved.withLock { $0 } }, factory, watcher)
    }

    @Test(.timeLimit(.minutes(1))) func proactivelyRefreshesExpiringTokenBeforeGatewayConnect() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let expiring = DiscordTestHarness.sampleSession(
            accessToken: "stale.access",
            refreshToken: "old.refresh",
            expiresAt: baseNow.addingTimeInterval(1800)
        )
        let refreshedWith = Mutex<String?>(nil)
        let (service, saved, factory, _) = makeService(
            session: expiring,
            refreshOAuth: { token in
                refreshedWith.withLock { $0 = token }
                return DiscordTokenResponse(accessToken: "fresh.access", refreshToken: "new.refresh", expiresIn: 604_800)
            },
            now: { baseNow }
        )

        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let socket = try #require(await factory.nextSocket())
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let identify = try #require(await socket.nextSent(op: 2))

        #expect(refreshedWith.withLock { $0 } == "old.refresh")
        #expect(identify["d", "token"].string == "Bearer fresh.access")
        #expect(saved()?.accessToken == "fresh.access")
        #expect(saved()?.refreshToken == "new.refresh")
        #expect(saved()?.expiresAt == baseNow.addingTimeInterval(604_800))

        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func reactivelyRefreshesOnGateway4004AndHandlesNetworkFailureWithoutWipingKeychain() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Refresh succeeds -> saves rotated tokens and reconnects with new Bearer token
        let (serviceOk, savedOk, factoryOk, _) = makeService(
            session: DiscordTestHarness.sampleSession(accessToken: "expired.access", refreshToken: "ref.1", expiresAt: baseNow.addingTimeInterval(604_800)),
            refreshOAuth: { _ in
                DiscordTokenResponse(accessToken: "rotated.access", refreshToken: "ref.2", expiresIn: 604_800)
            },
            now: { baseNow }
        )
        await serviceOk.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let s1 = try #require(await factoryOk.nextSocket())
        s1.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let firstIdentify = try #require(await s1.nextSent(op: 2))
        #expect(firstIdentify["d", "token"].string == "Bearer expired.access")
        s1.failWithClose(4004)

        let s2 = try #require(await factoryOk.nextSocket())
        s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let secondIdentify = try #require(await s2.nextSent(op: 2))
        #expect(secondIdentify["d", "token"].string == "Bearer rotated.access")
        #expect(savedOk()?.accessToken == "rotated.access")
        #expect(savedOk()?.refreshToken == "ref.2")
        s2.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"ok"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: serviceOk))
        await serviceOk.clearAndDisconnect()

        // 2. Refresh fails transiently (network error) -> retries the refresh, never re-Identifies with the rejected token
        let refreshAttempts = Mutex(0)
        let (serviceNet, savedNet, factoryNet, watcherNet) = makeService(
            session: DiscordTestHarness.sampleSession(accessToken: "access.net", refreshToken: "ref.net", expiresAt: baseNow.addingTimeInterval(604_800)),
            refreshOAuth: { _ in
                refreshAttempts.withLock { $0 += 1 }
                throw DiscordOAuthError.network("Offline")
            },
            now: { baseNow }
        )
        await serviceNet.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let sockNet = try #require(await factoryNet.nextSocket())
        sockNet.failWithClose(4004)
        try #require(await DiscordTestHarness.waitForFailed(on: serviceNet))
        #expect(savedNet()?.refreshToken == "ref.net", "transient refresh error must never wipe Keychain")
        #expect(watcherNet.isRunning)
        #expect(refreshAttempts.withLock { $0 } == 3)
        #expect(factoryNet.urls.count == 1, "a rejected token must never be sent again")
    }

    @Test(.timeLimit(.minutes(1))) func persistent4004StopsAfterOneRotationUntilTheUserRetries() async throws {
        let rotations = Mutex(0)
        let (service, _, factory, watcher) = makeService(
            session: DiscordTestHarness.sampleSession(accessToken: "tok.0", refreshToken: "ref.0"),
            refreshOAuth: { _ in
                let index = rotations.withLock { count -> Int in
                    count += 1
                    return count
                }
                return DiscordTokenResponse(accessToken: "tok.\(index)", refreshToken: "ref.\(index)", expiresIn: 604_800)
            }
        )
        await service.update(track: DiscordTestHarness.sampleTrack(id: "aaaaaaaaaaa"), preferences: DiscordPreferences(enabled: true))
        var tokens: [String?] = []
        for _ in 0..<2 {
            let socket = try #require(await factory.nextSocket())
            socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
            tokens.append(await socket.nextSent(op: 2)?["d", "token"].string)
            socket.failWithClose(4004)
        }
        #expect(tokens == ["Bearer tok.0", "Bearer tok.1"])
        #expect(await DiscordTestHarness.waitForState(.failed(String(localized: "Couldn't sign in to Discord.")), on: service))
        #expect(rotations.withLock { $0 } == 1)
        #expect(!watcher.isRunning, "auth failure is final, so nothing watches the network")

        // A new song must not rotate or Identify again
        await service.update(track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb"), preferences: DiscordPreferences(enabled: true))
        // Run the apply the debounce would, so the check doesn't depend on timing
        await service.applyLatestState()
        #expect(await service.gaveUpBecauseFatal)
        #expect(await service.gatewayTask == nil)
        #expect(await service.backoffSleepTask == nil)
        #expect(factory.urls.count == 2)
        #expect(rotations.withLock { $0 } == 1)

        // The user's retry rotates once more and never resends the rejected token
        await service.retry()
        let retried = try #require(await factory.nextSocket())
        retried.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        #expect(await retried.nextSent(op: 2)?["d", "token"].string == "Bearer tok.2")
        retried.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"auth"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))
        #expect(rotations.withLock { $0 } == 2)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func rateLimitedReplacementRetriesRefreshInsteadOfRejectedToken() async throws {
        let calls = Mutex(0)
        let (service, _, factory, _) = makeService(
            session: DiscordTestHarness.sampleSession(accessToken: "tok.old", refreshToken: "ref.old"),
            refreshOAuth: { _ in
                let count = calls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if count == 1 { throw DiscordOAuthError.rateLimited(.milliseconds(30)) }
                return DiscordTokenResponse(accessToken: "tok.new", refreshToken: "ref.new", expiresIn: 604_800)
            }
        )
        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let first = try #require(await factory.nextSocket())
        first.failWithClose(4004)
        let second = try #require(await factory.nextSocket())
        second.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        #expect(await second.nextSent(op: 2)?["d", "token"].string == "Bearer tok.new")
        #expect(calls.withLock { $0 } == 2)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func signOutClearsTheSessionPromptlyWithoutCancellingASlowRevoke() async throws {
        let saved = Mutex<DiscordPresenceService.Session?>(DiscordTestHarness.sampleSession(refreshToken: "ref.slow"))
        let revokeStarted = DiscordTestHarness.AsyncQueue<String>()
        let releaseRevoke = DiscordTestHarness.AsyncQueue<Void>()
        let revokeFinished = DiscordTestHarness.AsyncQueue<Bool>()
        let service = DiscordPresenceService(
            socketFactory: DiscordTestHarness.FakeSocketFactory(),
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            revokeOAuth: { token in
                revokeStarted.push(token)
                _ = try? await releaseRevoke.next()
                revokeFinished.push(Task.isCancelled)
            },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            config: DiscordTestHarness.fastConfig(shutdownTimeout: .milliseconds(60))
        )
        #expect(await service.state == .idle)
        await service.signOut()
        #expect(await service.state == .signedOut)
        #expect(saved.withLock { $0 } == nil)
        let revoked = try await revokeStarted.next()
        #expect(revoked == "ref.slow")
        // Outlast shutdownTimeout, which must not cut the revoke short
        try? await Task.sleep(for: .milliseconds(100))
        releaseRevoke.push(())
        let revokeWasCancelled = try await revokeFinished.next()
        #expect(!revokeWasCancelled)
    }

    @Test(.timeLimit(.minutes(1))) func failedSignInRevokesTheTokensItObtained() async throws {
        let revoked = DiscordTestHarness.AsyncQueue<String>()
        let saved = Mutex<DiscordPresenceService.Session?>(nil)
        let service = DiscordPresenceService(
            socketFactory: DiscordTestHarness.FakeSocketFactory(),
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            exchangeOAuth: { _, _, _ in
                DiscordTokenResponse(accessToken: "acc.orphan", refreshToken: "ref.orphan", expiresIn: 604_800)
            },
            revokeOAuth: { token in revoked.push(token) },
            fetchUser: { _ in throw YTMError(.network, "Offline") },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            config: DiscordTestHarness.fastConfig()
        )
        let request = try await service.beginSignIn()
        let callback = try #require(DiscordTestHarness.callbackURL(from: request))
        await #expect(throws: YTMError.self) { try await service.completeSignIn(callbackURL: callback) }
        let revokedToken = try await revoked.next()
        #expect(revokedToken == "ref.orphan")
        #expect(saved.withLock { $0 } == nil)
    }

    @Test(.timeLimit(.minutes(1))) func signOutMidRefreshDoesNotResurrectSession() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let refreshEntered = DiscordTestHarness.AsyncQueue<Void>()
        let releaseRefresh = DiscordTestHarness.AsyncQueue<Void>()
        let (service, saved, _, _) = makeService(
            session: DiscordTestHarness.sampleSession(
                accessToken: "old.tok", refreshToken: "ref.old", expiresAt: baseNow.addingTimeInterval(1800)
            ),
            refreshOAuth: { _ in
                refreshEntered.push(())
                _ = try? await releaseRefresh.next()
                return DiscordTokenResponse(accessToken: "zombie.tok", refreshToken: "zombie.ref", expiresIn: 604_800)
            },
            now: { baseNow }
        )

        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        try await refreshEntered.next()
        await service.signOut()
        releaseRefresh.push(())
        try? await Task.sleep(for: .milliseconds(30))

        #expect(await service.state == .signedOut)
        #expect(await service.user == nil)
        #expect(saved() == nil)
    }

    @Test(.timeLimit(.minutes(1))) func clearAndDisconnectMidRefreshStillPersistsRotatedTokens() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let refreshEntered = DiscordTestHarness.AsyncQueue<Void>()
        let releaseRefresh = DiscordTestHarness.AsyncQueue<Void>()
        let wasCancelled = Mutex(false)
        let (service, saved, factory, _) = makeService(
            session: DiscordTestHarness.sampleSession(
                accessToken: "old.tok", refreshToken: "ref.1", expiresAt: baseNow.addingTimeInterval(1800)
            ),
            refreshOAuth: { _ in
                refreshEntered.push(())
                _ = try? await releaseRefresh.next()
                wasCancelled.withLock { $0 = Task.isCancelled }
                return DiscordTokenResponse(accessToken: "rotated.tok", refreshToken: "ref.2", expiresIn: 604_800)
            },
            now: { baseNow }
        )

        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        try await refreshEntered.next()
        await service.clearAndDisconnect()
        releaseRefresh.push(())

        #expect(await DiscordTestHarness.waitUntil(timeout: .seconds(2)) { saved()?.refreshToken == "ref.2" })
        #expect(!wasCancelled.withLock { $0 })
        #expect(saved()?.accessToken == "rotated.tok")
        #expect(await service.state == .idle)
        #expect(factory.urls.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func proactiveRefreshTransientFailureFallsBackWhenValidAndBacksOffWhenExpired() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Token still has > 60 s left -> falls back to existing access token
        let (serviceValid, savedValid, factoryValid, _) = makeService(
            session: DiscordTestHarness.sampleSession(
                accessToken: "still.valid.tok", refreshToken: "valid.ref", expiresAt: baseNow.addingTimeInterval(1800)
            ),
            refreshOAuth: { _ in throw DiscordOAuthError.network("Offline") },
            now: { baseNow }
        )
        await serviceValid.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let socket = try #require(await factoryValid.nextSocket())
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let identify = try #require(await socket.nextSent(op: 2))
        #expect(identify["d", "token"].string == "Bearer still.valid.tok")
        socket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"fallback1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: serviceValid))
        #expect(savedValid()?.refreshToken == "valid.ref")
        await serviceValid.clearAndDisconnect()

        // 2. Token already expired -> backs off via handleTransientFailure without wiping Keychain
        let attempts = Mutex(0)
        let (serviceExpired, savedExpired, factoryExpired, watcherExpired) = makeService(
            session: DiscordTestHarness.sampleSession(
                accessToken: "expired.tok", refreshToken: "exp.ref", expiresAt: baseNow.addingTimeInterval(-10)
            ),
            refreshOAuth: { _ in
                attempts.withLock { $0 += 1 }
                throw DiscordOAuthError.network("Offline")
            },
            now: { baseNow }
        )
        await serviceExpired.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        try #require(await DiscordTestHarness.waitForFailed(on: serviceExpired))
        #expect(attempts.withLock { $0 } == 3)
        #expect(factoryExpired.urls.isEmpty)
        #expect(savedExpired()?.refreshToken == "exp.ref")
        #expect(watcherExpired.isRunning)
    }

    @Test(.timeLimit(.minutes(1))) func honoursTokenRefresh429RetryAfterWithoutHammeringEndpoint() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let timestamps = Mutex<[ContinuousClock.Instant]>([])
        let firstHit = DiscordTestHarness.AsyncQueue<Void>()
        let (service, _, factory, watcher) = makeService(
            session: DiscordTestHarness.sampleSession(
                accessToken: "old.acc", refreshToken: "ref.1", expiresAt: baseNow.addingTimeInterval(-10)
            ),
            refreshOAuth: { _ in
                let count = timestamps.withLock { list -> Int in
                    list.append(.now)
                    return list.count
                }
                if count == 1 {
                    firstHit.push(())
                    throw DiscordOAuthError.rateLimited(.milliseconds(160))
                }
                return DiscordTokenResponse(accessToken: "fresh.acc", refreshToken: "ref.2", expiresIn: 604_800)
            },
            now: { baseNow }
        )

        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        try await firstHit.next()
        try? await Task.sleep(for: .milliseconds(25))
        await service.sceneDidChange(active: true)
        watcher.triggerAvailable()

        let socket = try #require(await factory.nextSocket())
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let identify = try #require(await socket.nextSent(op: 2))
        #expect(identify["d", "token"].string == "Bearer fresh.acc")

        let hits = timestamps.withLock { $0 }
        #expect(hits.count == 2)
        #expect(hits[1] - hits[0] >= .milliseconds(120), "429 Retry-After cooldown must not be cut short")
        await service.clearAndDisconnect()
    }
}
