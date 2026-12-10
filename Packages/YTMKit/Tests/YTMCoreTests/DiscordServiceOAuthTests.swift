import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct DiscordPresenceServiceOAuthTests {
    @Test(.timeLimit(.minutes(1))) func proactivelyRefreshesExpiringTokenBeforeGatewayConnect() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let expiring = DiscordTestHarness.sampleSession(
            accessToken: "stale.access",
            refreshToken: "old.refresh",
            expiresAt: baseNow.addingTimeInterval(1800)
        )
        let saved = Mutex<DiscordPresenceService.Session?>(expiring)
        let refreshedWith = Mutex<String?>(nil)
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { token in
                refreshedWith.withLock { $0 = token }
                return DiscordTokenResponse(accessToken: "fresh.access", refreshToken: "new.refresh", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
        )

        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let socket = try #require(await factory.nextSocket())
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let identify = try #require(await socket.nextSent(op: 2))

        #expect(refreshedWith.withLock { $0 } == "old.refresh")
        #expect(identify["d", "token"].string == "Bearer fresh.access")
        #expect(saved.withLock { $0?.accessToken } == "fresh.access")
        #expect(saved.withLock { $0?.refreshToken } == "new.refresh")
        #expect(saved.withLock { $0?.expiresAt } == baseNow.addingTimeInterval(604_800))

        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func reactivelyRefreshesOnGateway4004AndHandlesNetworkFailureWithoutWipingKeychain() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Refresh succeeds -> saves rotated tokens and reconnects with new Bearer token
        let savedOk = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(accessToken: "expired.access", refreshToken: "ref.1", expiresAt: baseNow.addingTimeInterval(604_800))
        )
        let factoryOk = DiscordTestHarness.FakeSocketFactory()
        let serviceOk = DiscordPresenceService(
            socketFactory: factoryOk,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in
                DiscordTokenResponse(accessToken: "rotated.access", refreshToken: "ref.2", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            loadSession: { savedOk.withLock { $0 } },
            saveSession: { session in savedOk.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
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
        #expect(savedOk.withLock { $0?.accessToken } == "rotated.access")
        #expect(savedOk.withLock { $0?.refreshToken } == "ref.2")
        s2.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"ok"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: serviceOk))
        await serviceOk.clearAndDisconnect()

        // 2. Refresh fails transiently (network error) -> backs off and gives up without wiping Keychain
        let savedNet = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(accessToken: "access.net", refreshToken: "ref.net", expiresAt: baseNow.addingTimeInterval(604_800))
        )
        let factoryNet = DiscordTestHarness.FakeSocketFactory()
        let watcherNet = DiscordTestHarness.FakeNetworkWatcher()
        let serviceNet = DiscordPresenceService(
            socketFactory: factoryNet,
            networkWatcher: watcherNet,
            refreshOAuth: { _ in throw DiscordOAuthError.network("Offline") },
            revokeOAuth: { _ in },
            loadSession: { savedNet.withLock { $0 } },
            saveSession: { session in savedNet.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
        )
        await serviceNet.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        for _ in 0..<3 {
            let sock = try #require(await factoryNet.nextSocket())
            sock.failWithClose(4004)
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if case .failed = await serviceNet.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = await serviceNet.state else {
            Issue.record("Expected failed state after bounded transient 4004 refreshes")
            return
        }
        #expect(savedNet.withLock { $0?.refreshToken } == "ref.net", "transient refresh error must never wipe Keychain")
        #expect(watcherNet.isRunning)
    }

    @Test(.timeLimit(.minutes(1))) func reactivelyRefreshesOrRevokesOnExternalAssets401() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. 401 -> refresh succeeds -> updates Keychain and retries artwork fetch once with new token
        let savedOk = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(accessToken: "old.asset.tok", refreshToken: "ref.a", expiresAt: baseNow.addingTimeInterval(604_800))
        )
        let seenTokens = Mutex<[String]>([])
        let cacheOk = DiscordAssetCache(fetcher: { _, token in
            seenTokens.withLock { $0.append(token) }
            return token == "new.asset.tok" ? .resolved("mp:external/after-refresh") : .unauthorized
        })
        let factoryOk = DiscordTestHarness.FakeSocketFactory()
        let serviceOk = DiscordPresenceService(
            socketFactory: factoryOk,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in
                DiscordTokenResponse(accessToken: "new.asset.tok", refreshToken: "ref.b", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            assetCache: cacheOk,
            loadSession: { savedOk.withLock { $0 } },
            saveSession: { session in savedOk.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
        )
        await serviceOk.update(
            track: DiscordTestHarness.sampleTrack(thumbnail: "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"),
            preferences: DiscordPreferences(enabled: true)
        )
        let sock = try #require(await factoryOk.nextSocket())
        sock.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await sock.nextSent(op: 2)
        sock.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"asset1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: serviceOk))

        let waitDeadline = ContinuousClock.now + .seconds(2)
        while await cacheOk.cached(for: "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg") == nil,
              ContinuousClock.now < waitDeadline
        {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await cacheOk.cached(for: "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg") == "mp:external/after-refresh")
        #expect(savedOk.withLock { $0?.accessToken } == "new.asset.tok")
        #expect(savedOk.withLock { $0?.refreshToken } == "ref.b")
        #expect(seenTokens.withLock { $0 } == ["old.asset.tok", "new.asset.tok"])
        await serviceOk.clearAndDisconnect()

        // 2. 401 -> refresh fails with invalid_grant -> revokes session and emits accessRevoked
        let savedRevoked = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(accessToken: "dead.tok", refreshToken: "dead.ref", expiresAt: baseNow.addingTimeInterval(604_800))
        )
        let cacheRevoked = DiscordAssetCache(fetcher: { _, _ in .unauthorized })
        let serviceRevoked = DiscordPresenceService(
            socketFactory: DiscordTestHarness.FakeSocketFactory(),
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in throw DiscordOAuthError.invalidGrant },
            revokeOAuth: { _ in },
            assetCache: cacheRevoked,
            loadSession: { savedRevoked.withLock { $0 } },
            saveSession: { session in savedRevoked.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
        )
        let revokedTask = Task {
            var iterator = serviceRevoked.accessRevoked.makeAsyncIterator()
            return await iterator.next() != nil
        }
        await serviceRevoked.update(
            track: DiscordTestHarness.sampleTrack(thumbnail: "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"),
            preferences: DiscordPreferences(enabled: true)
        )
        #expect(await revokedTask.value)
        #expect(await DiscordTestHarness.waitForState(.signedOut, on: serviceRevoked))
        #expect(savedRevoked.withLock { $0 } == nil)
    }

    @Test(.timeLimit(.minutes(1))) func signOutRevokesRefreshTokenBestEffort() async throws {
        let saved = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(accessToken: "acc.out", refreshToken: "ref.to.revoke")
        )
        let revokedTokens = DiscordTestHarness.AsyncQueue<String>()
        let service = DiscordPresenceService(
            socketFactory: DiscordTestHarness.FakeSocketFactory(),
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            revokeOAuth: { token in revokedTokens.push(token) },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            config: DiscordTestHarness.fastConfig()
        )

        #expect(await service.state == .idle)
        await service.signOut()
        #expect(await service.state == .signedOut)
        #expect(saved.withLock { $0 } == nil)
        let revoked = try await revokedTokens.next()
        #expect(revoked == "ref.to.revoke")
    }

    @Test(.timeLimit(.minutes(1))) func coalescesConcurrentGatewayAndAssetRefreshIntoSingleCall() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let saved = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(
                accessToken: "old.tok", refreshToken: "ref.1", expiresAt: baseNow.addingTimeInterval(604_800)
            )
        )
        let refreshCalls = Mutex(0)
        let refreshEntered = DiscordTestHarness.AsyncQueue<Void>()
        let releaseRefresh = DiscordTestHarness.AsyncQueue<Void>()
        let cache = DiscordAssetCache(fetcher: { _, token in
            token == "fresh.tok" ? .resolved("mp:external/coalesced") : .unauthorized
        })
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in
                refreshCalls.withLock { $0 += 1 }
                refreshEntered.push(())
                _ = try? await releaseRefresh.next()
                return DiscordTokenResponse(accessToken: "fresh.tok", refreshToken: "ref.2", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            assetCache: cache,
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
        )

        let artwork = "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"
        await service.update(
            track: DiscordTestHarness.sampleTrack(thumbnail: artwork),
            preferences: DiscordPreferences(enabled: true)
        )
        let s1 = try #require(await factory.nextSocket())
        try await refreshEntered.next()

        // Gateway 4004 arrives while asset 401 refresh is still in flight
        s1.failWithClose(4004)
        try? await Task.sleep(for: .milliseconds(30))
        releaseRefresh.push(())

        let s2 = try #require(await factory.nextSocket())
        s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let identify = try #require(await s2.nextSent(op: 2))
        #expect(identify["d", "token"].string == "Bearer fresh.tok")

        let deadline = ContinuousClock.now + .seconds(2)
        while await cache.cached(for: artwork) == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await cache.cached(for: artwork) == "mp:external/coalesced")
        #expect(refreshCalls.withLock { $0 } == 1)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func signOutMidRefreshDoesNotResurrectSession() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let saved = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(
                accessToken: "old.tok", refreshToken: "ref.old", expiresAt: baseNow.addingTimeInterval(1800)
            )
        )
        let refreshEntered = DiscordTestHarness.AsyncQueue<Void>()
        let releaseRefresh = DiscordTestHarness.AsyncQueue<Void>()
        let service = DiscordPresenceService(
            socketFactory: DiscordTestHarness.FakeSocketFactory(),
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in
                refreshEntered.push(())
                _ = try? await releaseRefresh.next()
                return DiscordTokenResponse(accessToken: "zombie.tok", refreshToken: "zombie.ref", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
        )

        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        try await refreshEntered.next()
        await service.signOut()
        releaseRefresh.push(())
        try? await Task.sleep(for: .milliseconds(30))

        #expect(await service.state == .signedOut)
        #expect(await service.user == nil)
        #expect(saved.withLock { $0 } == nil)
    }

    @Test(.timeLimit(.minutes(1))) func clearAndDisconnectMidRefreshStillPersistsRotatedTokens() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let saved = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(
                accessToken: "old.tok", refreshToken: "ref.1", expiresAt: baseNow.addingTimeInterval(1800)
            )
        )
        let refreshEntered = DiscordTestHarness.AsyncQueue<Void>()
        let releaseRefresh = DiscordTestHarness.AsyncQueue<Void>()
        let wasCancelled = Mutex(false)
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in
                refreshEntered.push(())
                _ = try? await releaseRefresh.next()
                wasCancelled.withLock { $0 = Task.isCancelled }
                return DiscordTokenResponse(accessToken: "rotated.tok", refreshToken: "ref.2", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
        )

        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        try await refreshEntered.next()
        await service.clearAndDisconnect()
        releaseRefresh.push(())

        let deadline = ContinuousClock.now + .seconds(2)
        while saved.withLock({ $0?.refreshToken }) != "ref.2", ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(!wasCancelled.withLock { $0 })
        #expect(saved.withLock { $0?.accessToken } == "rotated.tok")
        #expect(saved.withLock { $0?.refreshToken } == "ref.2")
        #expect(await service.state == .idle)
        #expect(factory.urls.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func proactiveRefreshTransientFailureFallsBackWhenValidAndBacksOffWhenExpired() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Token still has > 60 s left -> falls back to existing access token
        let savedValid = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(
                accessToken: "still.valid.tok", refreshToken: "valid.ref", expiresAt: baseNow.addingTimeInterval(1800)
            )
        )
        let factoryValid = DiscordTestHarness.FakeSocketFactory()
        let serviceValid = DiscordPresenceService(
            socketFactory: factoryValid,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in throw DiscordOAuthError.network("Offline") },
            revokeOAuth: { _ in },
            loadSession: { savedValid.withLock { $0 } },
            saveSession: { session in savedValid.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
        )
        await serviceValid.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let socket = try #require(await factoryValid.nextSocket())
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let identify = try #require(await socket.nextSent(op: 2))
        #expect(identify["d", "token"].string == "Bearer still.valid.tok")
        socket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"fallback1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: serviceValid))
        #expect(savedValid.withLock { $0?.refreshToken } == "valid.ref")
        await serviceValid.clearAndDisconnect()

        // 2. Token already expired -> backs off via handleTransientFailure without wiping Keychain
        let savedExpired = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(
                accessToken: "expired.tok", refreshToken: "exp.ref", expiresAt: baseNow.addingTimeInterval(-10)
            )
        )
        let attempts = Mutex(0)
        let factoryExpired = DiscordTestHarness.FakeSocketFactory()
        let watcherExpired = DiscordTestHarness.FakeNetworkWatcher()
        let serviceExpired = DiscordPresenceService(
            socketFactory: factoryExpired,
            networkWatcher: watcherExpired,
            refreshOAuth: { _ in
                attempts.withLock { $0 += 1 }
                throw DiscordOAuthError.network("Offline")
            },
            revokeOAuth: { _ in },
            loadSession: { savedExpired.withLock { $0 } },
            saveSession: { session in savedExpired.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
        )
        await serviceExpired.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if case .failed = await serviceExpired.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = await serviceExpired.state else {
            Issue.record("Expected failed state after bounded expired-token refresh failures")
            return
        }
        #expect(attempts.withLock { $0 } == 3)
        #expect(factoryExpired.urls.isEmpty)
        #expect(savedExpired.withLock { $0?.refreshToken } == "exp.ref")
        #expect(watcherExpired.isRunning)
    }

    @Test(.timeLimit(.minutes(1))) func rejectsUnsafeRefreshTokenInPerformTokenRefresh() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let saved = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(
                accessToken: "old.acc", refreshToken: "good.ref", expiresAt: baseNow.addingTimeInterval(-10)
            )
        )
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in
                DiscordTokenResponse(accessToken: "new.acc", refreshToken: "bad\r\ntok", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
        )

        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if case .failed = await service.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = await service.state else {
            Issue.record("Expected failed state when refresh returns unsafe refresh_token")
            return
        }
        #expect(saved.withLock { $0?.refreshToken } == "good.ref")
        #expect(saved.withLock { $0?.accessToken } == "old.acc")
        #expect(factory.urls.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func honoursTokenRefresh429RetryAfterWithoutHammeringEndpoint() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let saved = Mutex<DiscordPresenceService.Session?>(
            DiscordTestHarness.sampleSession(
                accessToken: "old.acc", refreshToken: "ref.1", expiresAt: baseNow.addingTimeInterval(-10)
            )
        )
        let timestamps = Mutex<[ContinuousClock.Instant]>([])
        let firstHit = DiscordTestHarness.AsyncQueue<Void>()
        let factory = DiscordTestHarness.FakeSocketFactory()
        let watcher = DiscordTestHarness.FakeNetworkWatcher()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: watcher,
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
            revokeOAuth: { _ in },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            now: { baseNow },
            config: DiscordTestHarness.fastConfig()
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
