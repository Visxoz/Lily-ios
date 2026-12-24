import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct DiscordServicePolishTests {
    @Test(.timeLimit(.minutes(1))) func capturedAtStaysInvariantAcrossLaterApplyCalls() async throws {
        let wallClock = Mutex(Date(timeIntervalSince1970: 1_700_000_000))
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            now: { wallClock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig()
        )
        let captured = Date(timeIntervalSince1970: 1_700_000_000)
        await service.update(
            track: DiscordTestHarness.sampleTrack(position: 30, capturedAt: captured),
            preferences: DiscordPreferences(enabled: true)
        )
        let socket = try #require(await factory.nextSocket())
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await socket.nextSent(op: 2)
        socket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"inv1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))

        let first = try #require(await socket.nextSent(op: 3))
        let expectedStart: Int64 = (1_700_000_000 - 30) * 1000
        #expect(first["d", "activities"][0]["timestamps", "start"].int == Int(expectedStart))

        // Advance wall clock by 2 minutes and trigger applyLatestState via Settings visibility
        wallClock.withLock { $0 = $0.addingTimeInterval(120) }
        await service.setSettingsVisible(true)
        try? await Task.sleep(for: .milliseconds(40))
        #expect(socket.sentOp3Count == 1, "invariant timestamp must not drift or trigger a duplicate op 3")
        let desired = await service.desiredActivity
        #expect(desired?.startTimestamp == expectedStart)
        await service.clearAndDisconnect()
    }

    private func connect(_ service: DiscordPresenceService, _ factory: DiscordTestHarness.FakeSocketFactory, track: DiscordTrack) async throws -> DiscordTestHarness.FakeSocket {
        await service.update(track: track, preferences: DiscordPreferences(enabled: true))
        let socket = try #require(await factory.nextSocket())
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await socket.nextSent(op: 2)
        socket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"art1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))
        return socket
    }

    @Test(.timeLimit(.minutes(1))) func refusedLookupSendsNoImageAndStopsAsking() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let asked = DiscordTestHarness.AsyncQueue<String>()
        let calls = Mutex(0)
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { url, _ in
                calls.withLock { $0 += 1 }
                asked.push(url)
                return .refused
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let connectedAt = ContinuousClock.now
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(thumbnail: "https://i.ytimg.com/vi/one/hqdefault.jpg"))
        let first = try #require(await socket.nextSent(op: 3))
        #expect(first["d", "activities"][0]["assets", "large_image"].string == nil)
        #expect(ContinuousClock.now - connectedAt < .seconds(5), "a refusal sends the text at once")
        _ = try await asked.next()
        #expect(await DiscordTestHarness.waitUntil { await service.assetCache.refused })

        await service.update(
            track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", title: "Next", thumbnail: "https://i.ytimg.com/vi/two/hqdefault.jpg"),
            preferences: DiscordPreferences(enabled: true)
        )
        let next = try #require(await socket.nextSent(op: 3))
        #expect(next["d", "activities"][0]["details"].string == "Next")
        #expect(next["d", "activities"][0]["assets", "large_image"].string == nil)
        #expect(await service.assetLookup?.url == nil)
        #expect(calls.withLock { $0 } == 1)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func lookupRunsConcurrentlyWithGatewayHandshakeAndNeverRunsOffline() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let asked = DiscordTestHarness.AsyncQueue<String>()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { url, _ in
                asked.push(url)
                return .resolved("mp:external/ready")
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let art = "https://i.ytimg.com/vi/ready/hqdefault.jpg"
        await service.update(track: DiscordTestHarness.sampleTrack(thumbnail: art), preferences: DiscordPreferences(enabled: true))
        let socket = try #require(await factory.nextSocket())
        // Wait until HELLO proves TCP/TLS reachability before asking for external assets
        try? await Task.sleep(for: .milliseconds(25))
        #expect(await service.assetLookup == nil)

        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await socket.nextSent(op: 2)
        // Once HELLO arrives, lookup starts concurrently before READY lands
        #expect(try await asked.next() == art)
        socket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"ready1"}}"#)
        let withArt = try #require(await socket.nextSent(op: 3))
        #expect(withArt["d", "activities"][0]["assets", "large_image"].string == "mp:external/ready")

        // Once the gateway is down, a new track looks nothing up while disconnected
        await service.clearAndDisconnect()
        await service.update(
            track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", thumbnail: "https://i.ytimg.com/vi/offline/hqdefault.jpg"),
            preferences: DiscordPreferences(enabled: true)
        )
        await service.applyLatestState()
        #expect(await service.state != .connected)
        #expect(await service.assetLookup?.url == nil)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func assetCachePersistsAcrossRelaunchAndClearsOnSignOut() async throws {
        let cacheURL = URL.temporaryDirectory.appending(path: "discord-assets-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let art = "https://i.ytimg.com/vi/persisted/hqdefault.jpg"

        let factory1 = DiscordTestHarness.FakeSocketFactory()
        let lookups1 = Mutex(0)
        let service1 = DiscordPresenceService(
            socketFactory: factory1,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { _, _ in
                lookups1.withLock { $0 += 1 }
                return .resolved("mp:external/persisted")
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig(),
            assetCacheURL: cacheURL
        )
        let s1 = try await connect(service1, factory1, track: DiscordTestHarness.sampleTrack(thumbnail: art))
        let first = try #require(await s1.nextSent(op: 3))
        #expect(first["d", "activities"][0]["assets", "large_image"].string == "mp:external/persisted")
        let firstLookups = lookups1.withLock { $0 }
        #expect(firstLookups == 1)
        await service1.assetCacheSaveTask?.value
        await service1.clearAndDisconnect()

        // A relaunch with the same cache file and account reuses the key with zero external-assets requests
        let factory2 = DiscordTestHarness.FakeSocketFactory()
        let lookups2 = Mutex(0)
        let service2 = DiscordPresenceService(
            socketFactory: factory2,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            revokeOAuth: { _ in },
            lookUpAsset: { _, _ in
                lookups2.withLock { $0 += 1 }
                return .resolved("mp:external/unexpected")
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig(),
            assetCacheURL: cacheURL
        )
        let s2 = try await connect(service2, factory2, track: DiscordTestHarness.sampleTrack(thumbnail: art))
        let second = try #require(await s2.nextSent(op: 3))
        #expect(second["d", "activities"][0]["assets", "large_image"].string == "mp:external/persisted")
        let secondLookups = lookups2.withLock { $0 }
        #expect(secondLookups == 0)

        await service2.signOut()
        await service2.assetCacheSaveTask?.value
        #expect(!FileManager.default.fileExists(atPath: cacheURL.path(percentEncoded: false)))
    }

    @Test(.timeLimit(.minutes(1))) func unusableArtIsRememberedPerURLWithoutBlockingOthers() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let asked = DiscordTestHarness.AsyncQueue<String>()
        let badCalls = Mutex(0)
        let bad = "https://i.ytimg.com/vi/bad/hqdefault.jpg"
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { url, _ in
                if url == bad { badCalls.withLock { $0 += 1 } }
                asked.push(url)
                return url == bad ? .unusable : .resolved("mp:external/good")
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(thumbnail: bad))
        _ = await socket.nextSent(op: 3)
        #expect(try await asked.next() == bad)
        #expect(await DiscordTestHarness.waitUntil { await service.assetLookup?.url == nil })

        let good = "https://i.ytimg.com/vi/good/hqdefault.jpg"
        await service.update(track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", title: "Good", thumbnail: good), preferences: DiscordPreferences(enabled: true))
        #expect(try await asked.next() == good, "a bad answer for one URL sets no global cooldown")
        let goodArt = try #require(await socket.nextSent(op: 3))
        #expect(goodArt["d", "activities"][0]["details"].string == "Good")
        #expect(goodArt["d", "activities"][0]["assets", "large_image"].string == "mp:external/good")

        await service.update(track: DiscordTestHarness.sampleTrack(id: "ccccccccccc", title: "Bad Again", thumbnail: bad), preferences: DiscordPreferences(enabled: true))
        let again = try #require(await socket.nextSent(op: 3))
        #expect(again["d", "activities"][0]["assets", "large_image"].string == nil)
        #expect(await service.assetLookup?.url == nil)
        #expect(badCalls.withLock { $0 } == 1)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func skippingCancelsTheOlderLookupWhichRecordsNothing() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let started = DiscordTestHarness.AsyncQueue<String>()
        let cancelled = DiscordTestHarness.AsyncQueue<String>()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { url, _ in
                started.push(url)
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    cancelled.push(url)
                }
                return .resolved("mp:external/late")
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let first = "https://i.ytimg.com/vi/first/hqdefault.jpg"
        let second = "https://i.ytimg.com/vi/second/hqdefault.jpg"
        _ = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(thumbnail: first))
        #expect(try await started.next() == first)
        await service.update(track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", thumbnail: second), preferences: DiscordPreferences(enabled: true))
        #expect(try await cancelled.next() == first)
        #expect(try await started.next() == second)
        #expect(await service.assetLookup?.url == second)
        var cache = await service.assetCache
        let firstArt = cache.artwork(for: first)
        #expect(firstArt == .unknown, "a cancelled lookup records nothing")
        await service.clearAndDisconnect()
        #expect(try await cancelled.next() == second)
    }

    @Test(.timeLimit(.minutes(1))) func skippingAWaitingSongToOneWithoutArtSendsItAtOnce() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let started = DiscordTestHarness.AsyncQueue<String>()
        let cancelled = DiscordTestHarness.AsyncQueue<String>()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { url, _ in
                started.push(url)
                guard url.contains("held") else { return .resolved("mp:external/quick") }
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    cancelled.push(url)
                }
                return .resolved("mp:external/held")
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let quick = "https://i.ytimg.com/vi/quick/hqdefault.jpg"
        let held = "https://i.ytimg.com/vi/held/hqdefault.jpg"
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(title: "Quick", thumbnail: quick))
        let first = try #require(await socket.nextSent(op: 3))
        #expect(first["d", "activities"][0]["assets", "large_image"].string == "mp:external/quick")

        await service.update(track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", title: "Held", thumbnail: held), preferences: DiscordPreferences(enabled: true))
        #expect(try await started.next() == quick)
        #expect(try await started.next() == held)

        // A song with no shareable art has nothing to wait for, so it replaces the wait at once
        await service.update(track: DiscordTestHarness.sampleTrack(id: "ccccccccccc", title: "No Art"), preferences: DiscordPreferences(enabled: true))
        #expect(try await cancelled.next() == held)
        let current = try #require(await socket.nextSent(op: 3))
        #expect(current["d", "activities"][0]["details"].string == "No Art")
        #expect(!current["d", "activities"][0]["assets"].exists)
        #expect(socket.sentOp3Count == 2, "the waiting song was never sent")
        #expect(await service.assetLookup?.url == nil)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func unauthorisedLookupRefreshesOnceThenStopsForTheSession() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let clock = Mutex(ContinuousClock.now)
        let asked = DiscordTestHarness.AsyncQueue<String>()
        let refreshes = Mutex(0)
        let saved = Mutex<DiscordPresenceService.Session?>(DiscordTestHarness.sampleSession(accessToken: "old.tok", refreshToken: "ref.1"))
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in
                refreshes.withLock { $0 += 1 }
                return DiscordTokenResponse(accessToken: "new.tok", refreshToken: "ref.2", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            lookUpAsset: { _, token in
                asked.push(token)
                return .unauthorised
            },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            monotonicNow: { clock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig()
        )
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(thumbnail: "https://i.ytimg.com/vi/auth/hqdefault.jpg"))
        #expect(try await asked.next() == "old.tok")
        #expect(try await asked.next() == "new.tok")
        #expect(await DiscordTestHarness.waitUntil { await service.assetLookup?.url == nil })
        #expect(await service.assetCache.refused, "a 401 on the freshly refreshed token declines this client")
        #expect(refreshes.withLock { $0 } == 1)

        // Well past any cooldown, a new song still neither looks up nor rotates the token again
        clock.withLock { $0 += .seconds(3600) }
        _ = await socket.nextSent(op: 3)
        await service.update(
            track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", title: "Later", thumbnail: "https://i.ytimg.com/vi/later/hqdefault.jpg"),
            preferences: DiscordPreferences(enabled: true)
        )
        let later = try #require(await socket.nextSent(op: 3))
        #expect(later["d", "activities"][0]["details"].string == "Later")
        #expect(await service.assetLookup?.url == nil)
        #expect(refreshes.withLock { $0 } == 1)
        #expect(saved.withLock { $0?.accessToken } == "new.tok")
        await service.clearAndDisconnect()
    }

    /// A lookup sleeping out a cooldown, which the tests end by advancing the injected clock and applying
    private func retryIsWaiting(_ service: DiscordPresenceService) async -> Bool {
        await DiscordTestHarness.waitUntil { await service.assetLookup?.retryAt != nil }
    }

    @Test(.timeLimit(.minutes(1))) func refreshOfTheOldSessionNeverLandsOnANewSignIn() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let wallClock = Mutex(Date.now)
        let saved = Mutex<DiscordPresenceService.Session?>(DiscordTestHarness.sampleSession(accessToken: "a.tok", refreshToken: "a.ref"))
        let refreshing = DiscordTestHarness.AsyncQueue<String>()
        let releaseRefresh = DiscordTestHarness.AsyncQueue<Void>()
        let clearParked = DiscordTestHarness.AsyncQueue<Void>()
        let releaseClear = DiscordTestHarness.AsyncQueue<Void>()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            exchangeOAuth: { _, _, _ in DiscordTokenResponse(accessToken: "b.tok", refreshToken: "b.ref", expiresIn: 604_800) },
            refreshOAuth: { refreshToken in
                refreshing.push(refreshToken)
                _ = try? await releaseRefresh.next()
                return DiscordTokenResponse(accessToken: "a2.tok", refreshToken: "a2.ref", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            fetchUser: { _ in DiscordUser(id: "77", username: "second", globalName: nil, avatar: nil) },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            now: { wallClock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig()
        )
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack())
        _ = await socket.nextSent(op: 3)
        // Parking the sign-in's clear frame holds open its window, the new generation with the old session
        socket.setSendHook { text in
            guard let json = try? JSON(data: Data(text.utf8)), json["op"].int == 3, json["d", "activities"].array.isEmpty else { return }
            clearParked.push(())
            _ = try? await releaseClear.next()
        }
        let request = try await service.beginSignIn()
        let callback = try #require(DiscordTestHarness.callbackURL(from: request))
        let signIn = Task { try await service.completeSignIn(callbackURL: callback) }
        try await clearParked.next()

        // The old session expires, so a gateway start inside the window refreshes its token under the new generation
        wallClock.withLock { $0 += 8 * 86_400 }
        await service.update(track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb"), preferences: DiscordPreferences(enabled: true))
        #expect(try await refreshing.next() == "a.ref")
        releaseClear.push(())
        #expect(try await signIn.value.id == "77")
        #expect(saved.withLock { $0?.accessToken } == "b.tok")

        releaseRefresh.push(())
        #expect(await DiscordTestHarness.waitUntil { await service.refreshTask == nil })
        #expect(saved.withLock { $0?.accessToken } == "b.tok", "the old account's refresh must not replace the new sign-in")
        #expect(await service.user?.id == "77")
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func failedRefreshKeepsTheSessionsOneRefreshForLater() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let clock = Mutex(ContinuousClock.now)
        let asked = DiscordTestHarness.AsyncQueue<String>()
        let refreshes = Mutex(0)
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in
                let call = refreshes.withLock { $0 += 1; return $0 }
                guard call > 1 else { throw URLError(.timedOut) }
                return DiscordTokenResponse(accessToken: "new.tok", refreshToken: "ref.2", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            lookUpAsset: { _, token in
                asked.push(token)
                return token == "new.tok" ? .resolved("mp:external/fresh") : .unauthorised
            },
            loadSession: { DiscordTestHarness.sampleSession(accessToken: "old.tok", refreshToken: "ref.1") },
            saveSession: { _ in },
            monotonicNow: { clock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig()
        )
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(thumbnail: "https://i.ytimg.com/vi/claim/hqdefault.jpg"))
        #expect(try await asked.next() == "old.tok")
        // The failed refresh is a transient failure, the claim stays, and the retry after the cooldown may refresh
        #expect(await retryIsWaiting(service))
        #expect(await service.assetCache.usedRefresh == false)
        #expect(await service.assetCache.refused == false)
        let cleared = try #require(await socket.nextSent(op: 3))
        #expect(cleared["d", "activities"].array.isEmpty, "the failure's clear sets status without a song")

        clock.withLock { $0 += DiscordAssetCache.failureCooldown }
        await service.applyLatestState()
        #expect(try await asked.next() == "old.tok")
        #expect(try await asked.next() == "new.tok")
        let frame = try #require(await socket.nextSent(op: 3))
        #expect(frame["d", "activities"][0]["assets", "large_image"].string == "mp:external/fresh")
        #expect(await service.assetCache.usedRefresh)
        #expect(refreshes.withLock { $0 } == 2)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func rapidSkipsStartOneLookupPerDebounce() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let asked = DiscordTestHarness.AsyncQueue<String>()
        let calls = Mutex(0)
        var config = DiscordTestHarness.fastConfig()
        // Long enough never to fire on its own, so the test applies when the window would close
        config.debounce = .seconds(3600)
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { url, _ in
                calls.withLock { $0 += 1 }
                asked.push(url)
                return .resolved("mp:external/last")
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: config
        )
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack())
        _ = await socket.nextSent(op: 3)
        for index in 0..<5 {
            await service.update(
                track: DiscordTestHarness.sampleTrack(id: "skip\(index)xxxxx", title: "Skip \(index)", thumbnail: "https://i.ytimg.com/vi/skip\(index)/hqdefault.jpg"),
                preferences: DiscordPreferences(enabled: true)
            )
        }
        #expect(await service.assetLookup == nil, "no lookup starts before the debounce applies")
        await service.applyLatestState()
        #expect(try await asked.next() == "https://i.ytimg.com/vi/skip4/hqdefault.jpg")
        let frame = try #require(await socket.nextSent(op: 3))
        #expect(frame["d", "activities"][0]["details"].string == "Skip 4")
        #expect(frame["d", "activities"][0]["assets", "large_image"].string == "mp:external/last")
        #expect(await DiscordTestHarness.settled(service))
        #expect(await service.assetLookup == nil)
        #expect(calls.withLock { $0 } == 1, "five skips inside one debounce cost one request")
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func droppedSocketCancelsTheRetryUntilReadyAgain() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let clock = Mutex(ContinuousClock.now)
        let asked = DiscordTestHarness.AsyncQueue<String>()
        let calls = Mutex(0)
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { url, _ in
                asked.push(url)
                let call = calls.withLock { $0 += 1; return $0 }
                return call == 1 ? .failed : .resolved("mp:external/back")
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            monotonicNow: { clock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig()
        )
        let art = "https://i.ytimg.com/vi/drop/hqdefault.jpg"
        let first = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(thumbnail: art))
        #expect(try await asked.next() == art)
        #expect(await retryIsWaiting(service), "the retry is waiting out its cooldown")

        // The socket drops mid-cooldown, the retry goes with it and nothing is asked while offline
        first.failWithClose(4000)
        let second = try #require(await factory.nextSocket())
        #expect(await service.assetLookup == nil, "no lookup or retry wait is left to fire while disconnected")
        #expect(calls.withLock { $0 } == 1)

        second.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await second.nextSent(op: 6)
        second.push(#"{"op":0,"s":2,"t":"RESUMED","d":{}}"#)
        // The cooldown lives in the cache, so the resumed session replays the clear and waits it out again
        let replayed = try #require(await second.nextSent(op: 3))
        #expect(replayed["d", "activities"].array.isEmpty)
        #expect(await retryIsWaiting(service))
        #expect(calls.withLock { $0 } == 1)

        clock.withLock { $0 += DiscordAssetCache.failureCooldown }
        await service.applyLatestState()
        #expect(try await asked.next() == art, "reconnecting restarts the lookup")
        let back = try #require(await second.nextSent(op: 3))
        #expect(back["d", "activities"][0]["assets", "large_image"].string == "mp:external/back")
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func signOutClearsArtworkAndCancelsTheLookup() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let started = DiscordTestHarness.AsyncQueue<String>()
        let cancelled = DiscordTestHarness.AsyncQueue<Void>()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            revokeOAuth: { _ in },
            lookUpAsset: { url, _ in
                started.push(url)
                guard url.contains("slow") else { return .resolved("mp:external/fast") }
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    cancelled.push(())
                }
                return .failed
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let fast = "https://i.ytimg.com/vi/fast/hqdefault.jpg"
        let slow = "https://i.ytimg.com/vi/slow/hqdefault.jpg"
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(thumbnail: fast))
        _ = await socket.nextSent(op: 3)
        await service.update(track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", thumbnail: slow), preferences: DiscordPreferences(enabled: true))
        #expect(try await started.next() == fast)
        #expect(try await started.next() == slow)

        await service.signOut()
        try await cancelled.next()
        #expect(await service.assetLookup?.url == nil, "no lookup or retry wait survives sign-out")
        var cache = await service.assetCache
        let fastArt = cache.artwork(for: fast)
        #expect(fastArt == .unknown)
    }

    @Test(.timeLimit(.minutes(1))) func transientFailureClearsOnceThenRetriesAtTheCooldown() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let clock = Mutex(ContinuousClock.now)
        let calls = Mutex(0)
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { _, _ in
                let call = calls.withLock { $0 += 1; return $0 }
                return call == 1 ? .failed : .resolved("mp:external/retry")
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            monotonicNow: { clock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig()
        )
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack())
        _ = await socket.nextSent(op: 3)
        await service.update(
            track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", title: "Retry", thumbnail: "https://i.ytimg.com/vi/retry/hqdefault.jpg"),
            preferences: DiscordPreferences(enabled: true)
        )
        let cleared = try #require(await socket.nextSent(op: 3))
        #expect(cleared["d", "activities"].array.isEmpty, "the previous song is not left up as stale")
        #expect(await retryIsWaiting(service))

        // A second short of the cooldown nothing is retried, at the cooldown the retry goes out
        clock.withLock { $0 += DiscordAssetCache.failureCooldown - .seconds(1) }
        await service.applyLatestState()
        #expect(await service.assetLookup?.retryAt != nil)
        #expect(calls.withLock { $0 } == 1)
        clock.withLock { $0 += .seconds(1) }
        await service.applyLatestState()
        let full = try #require(await socket.nextSent(op: 3))
        #expect(full["d", "activities"][0]["details"].string == "Retry")
        #expect(full["d", "activities"][0]["assets", "large_image"].string == "mp:external/retry")
        #expect(calls.withLock { $0 } == 2)
        #expect(await DiscordTestHarness.settled(service))
        #expect(socket.sentOp3Count == 3)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func rateLimitHonoursRetryAfterAndPauseCancelsTheRetry() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let clock = Mutex(ContinuousClock.now)
        let calls = Mutex(0)
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { _, _ in
                let call = calls.withLock { $0 += 1; return $0 }
                return .rateLimited(call == 1 ? .seconds(30) : .seconds(300))
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            monotonicNow: { clock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig()
        )
        let art = "https://i.ytimg.com/vi/limited/hqdefault.jpg"
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack())
        _ = await socket.nextSent(op: 3)
        await service.update(track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", thumbnail: art), preferences: DiscordPreferences(enabled: true))
        let cleared = try #require(await socket.nextSent(op: 3))
        #expect(cleared["d", "activities"].array.isEmpty)
        #expect(await retryIsWaiting(service))

        // Retry-After, not the 60 s failure cooldown, decides when the retry goes
        clock.withLock { $0 += .seconds(29) }
        await service.applyLatestState()
        #expect(calls.withLock { $0 } == 1, "the retry honours Retry-After")
        clock.withLock { $0 += .seconds(1) }
        await service.applyLatestState()
        // The second limit's longer cooldown proves its answer was recorded and applied before checking
        let now = clock.withLock { $0 }
        #expect(await DiscordTestHarness.waitUntil {
            await service.assetCache.cooldownEnd(at: now).map { $0 > now + .seconds(200) } ?? false
        })
        #expect(await retryIsWaiting(service), "the next retry is waiting")
        #expect(await DiscordTestHarness.settled(service))
        #expect(socket.sentOp3Count == 2, "a second rate limit sends no second clear")

        // Pausing drops the retry wait, and the presence is already clear
        await service.update(track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", playing: false, thumbnail: art), preferences: DiscordPreferences(enabled: true))
        #expect(await DiscordTestHarness.waitUntil { await service.assetLookup?.url == nil })
        #expect(await DiscordTestHarness.settled(service))
        #expect(socket.sentOp3Count == 2)
        #expect(calls.withLock { $0 } == 2)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func waitOutlastsOtherAppliesButNotASkipOrPause() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let started = DiscordTestHarness.AsyncQueue<String>()
        let cancelled = DiscordTestHarness.AsyncQueue<String>()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { url, _ in
                started.push(url)
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    cancelled.push(url)
                }
                return .failed
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack())
        _ = await socket.nextSent(op: 3)
        let one = "https://i.ytimg.com/vi/one/hqdefault.jpg"
        let two = "https://i.ytimg.com/vi/two/hqdefault.jpg"
        await service.update(track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", title: "One", thumbnail: one), preferences: DiscordPreferences(enabled: true))
        #expect(try await started.next() == one)

        await service.sceneDidChange(active: true)
        await service.setSettingsVisible(true)
        await service.retry()
        await service.applyLatestState()
        await service.settingsTask?.value
        await service.retryTask?.value
        #expect(await service.awaitingArtwork)
        #expect(await DiscordTestHarness.settled(service))
        #expect(socket.sentOp3Count == 1, "nothing goes out while the art is pending")
        #expect(await service.assetLookup?.url == one)

        // A skip moves the wait to the new song and cancels the old lookup
        await service.update(track: DiscordTestHarness.sampleTrack(id: "ccccccccccc", title: "Two", thumbnail: two), preferences: DiscordPreferences(enabled: true))
        #expect(try await cancelled.next() == one)
        #expect(try await started.next() == two)
        #expect(await service.assetLookup?.url == two)
        #expect(socket.sentOp3Count == 1, "the previous song stays up untouched")

        // Pausing clears at once rather than waiting for the art
        let pausedAt = ContinuousClock.now
        await service.update(
            track: DiscordTestHarness.sampleTrack(id: "ccccccccccc", title: "Two", playing: false, thumbnail: two),
            preferences: DiscordPreferences(enabled: true)
        )
        let cleared = try #require(await socket.nextSent(op: 3))
        #expect(cleared["d", "activities"].array.isEmpty)
        #expect(ContinuousClock.now - pausedAt < .seconds(5))
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func deliberateTeardownClearsFailuresOnlyAfterAStableSession(stable: Bool) async throws {
        let clock = Mutex(ContinuousClock.now)
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            monotonicNow: { clock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig(stableConnection: .seconds(60))
        )
        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        for _ in 0..<2 {
            try #require(await factory.nextSocket()).failWithClose(4000)
        }
        let socket = try #require(await factory.nextSocket())
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await socket.nextSent(op: 2)
        socket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"stable1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))
        #expect(await service.preReadyFailures == 2)

        if stable { clock.withLock { $0 += .seconds(61) } }
        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: false))
        await service.applyLatestState()
        #expect(await service.preReadyFailures == (stable ? 0 : 2))
    }

    @Test(.timeLimit(.minutes(1))) func scopedSendingPresenceSocketIDSurvivesStalledReconnect() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let sendBlocked = DiscordTestHarness.AsyncQueue<Void>()
        let releaseStalledSend = DiscordTestHarness.AsyncQueue<Void>()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        await service.update(track: DiscordTestHarness.sampleTrack(id: "aaaaaaaaaaa", title: "Track One"), preferences: DiscordPreferences(enabled: true))
        let s1 = try #require(await factory.nextSocket())
        s1.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await s1.nextSent(op: 2)
        s1.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"stall1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))
        _ = await s1.nextSent(op: 3)

        // Block the next op 3 send on s1 while runSocketSession is waiting on receive()
        s1.setSendHook { text in
            guard let json = try? JSON(data: Data(text.utf8)), json["op"].int == 3 else { return }
            sendBlocked.push(())
            _ = try? await releaseStalledSend.next()
            throw URLError(.networkConnectionLost)
        }
        await service.update(track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", title: "Track Two"), preferences: DiscordPreferences(enabled: true))
        try await sendBlocked.next()

        // While s1's op 3 send is still suspended, s1 drops and s2 connects
        s1.failWithClose(4000)
        let s2 = try #require(await factory.nextSocket())
        s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await s2.nextSent(op: 6)
        s2.push(#"{"op":0,"s":2,"t":"RESUMED","d":{}}"#)

        // s2 must publish Track Two immediately even while s1's send is still in flight
        let s2Presence = try #require(await s2.nextSent(op: 3))
        #expect(s2Presence["d", "activities"][0]["details"].string == "Track Two")

        // Unwinding s1's stale send must not disrupt s2
        releaseStalledSend.push(())
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await service.state == .connected)
        #expect(s2.closedCodes.isEmpty)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func repeatedRefreshTapsCoalesceWithinTheSendInterval() async throws {
        let (service, factory, _) = DiscordTestHarness.makeService(
            config: DiscordTestHarness.fastConfig(minSendInterval: .milliseconds(80))
        )
        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let socket = try #require(await factory.nextSocket())
        // Timed as they're sent, as the test itself may be slow to see them
        let sentAt = Mutex<[ContinuousClock.Instant]>([])
        socket.setSendHook { text in
            if try JSON(data: Data(text.utf8))["op"].int == 3 { sentAt.withLock { $0.append(.now) } }
        }
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await socket.nextSent(op: 2)
        socket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"refresh1"}}"#)
        _ = await socket.nextSent(op: 3)

        // All in one turn on the actor, so no refresh goes out between taps
        let tapThrice = { @Sendable (service: isolated DiscordPresenceService) in
            for _ in 0..<3 { service.retry() }
        }
        await tapThrice(service)
        let refreshed = try #require(await socket.nextSent(op: 3))
        #expect(refreshed["d", "activities"][0]["details"].string == "Borderline")
        let times = sentAt.withLock(\.self)
        #expect(times.count == 2 && times[1] - times[0] >= .milliseconds(80), "refresh must wait out minSendInterval")
        try? await Task.sleep(for: .milliseconds(120))
        #expect(socket.sentOp3Count == 2, "three taps send one refresh")
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func closeCode4000BacksOffPreAndPostReady() async throws {
        // 1. Pre-READY 4000 backs off with minBackoff and stops after maxPreReadyFailures
        let (preService, preFactory, _) = DiscordTestHarness.makeService()
        let preStart = ContinuousClock.now
        await preService.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        for _ in 0..<3 {
            let sock = try #require(await preFactory.nextSocket())
            sock.failWithClose(4000)
        }
        guard await DiscordTestHarness.waitForFailed(on: preService) else {
            Issue.record("Expected failed state after 3 pre-READY 4000 closes")
            return
        }
        #expect(ContinuousClock.now - preStart >= .milliseconds(25), "pre-READY 4000 must sleep minBackoff")
        await preService.clearAndDisconnect()

        // 2. Post-READY repeated 4000s back off instead of spinning at 0 ms
        let postFactory = DiscordTestHarness.FakeSocketFactory()
        let postService = DiscordPresenceService(
            socketFactory: postFactory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        await postService.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        var times: [ContinuousClock.Instant] = []
        for index in 0..<3 {
            let sock = try #require(await postFactory.nextSocket())
            times.append(.now)
            if index == 2 { break }
            sock.setSendHook { text in
                if let json = try? JSON(data: Data(text.utf8)), json["op"].int == 3 {
                    throw URLError(.networkConnectionLost)
                }
            }
            sock.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
            if index == 0 {
                _ = await sock.nextSent(op: 2)
                sock.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"spin1"}}"#)
            } else {
                _ = await sock.nextSent(op: 6)
                sock.push(#"{"op":0,"s":2,"t":"RESUMED","d":{}}"#)
            }
        }
        #expect(times[2] - times[1] >= .milliseconds(10), "repeated post-READY 4000 must back off")
        await postService.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func closeCodes1000And4006ClearResumeStateAfterReady() async throws {
        for closeCode in [1000, 4006] {
            let factory = DiscordTestHarness.FakeSocketFactory()
            let service = DiscordPresenceService(
                socketFactory: factory,
                networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
                loadSession: { DiscordTestHarness.sampleSession() },
                saveSession: { _ in },
                config: DiscordTestHarness.fastConfig()
            )
            await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
            let s1 = try #require(await factory.nextSocket())
            s1.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
            _ = await s1.nextSent(op: 2)
            s1.push(#"{"op":0,"s":5,"t":"READY","d":{"session_id":"res1","resume_gateway_url":"wss://r.discord.gg"}}"#)
            #expect(await DiscordTestHarness.waitForState(.connected, on: service))
            _ = await s1.nextSent(op: 3)

            s1.failWithClose(closeCode)
            let s2 = try #require(await factory.nextSocket())
            #expect(factory.urls.last?.absoluteString == DiscordGateway.defaultURL?.absoluteString)
            s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
            let freshIdentify = try #require(await s2.nextSent(op: 2))
            #expect(freshIdentify["op"].int == 2)
            await service.clearAndDisconnect()
        }
    }

    @Test(.timeLimit(.minutes(1))) func bufferingStaysEligibleWithoutTimestampsInBackground() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let prefs = DiscordPreferences(enabled: true, showWhenPaused: false)
        await service.update(track: DiscordTestHarness.sampleTrack(playing: true, buffering: true), preferences: prefs)
        let socket = try #require(await factory.nextSocket())
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await socket.nextSent(op: 2)
        socket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"buf1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))

        let frame = try #require(await socket.nextSent(op: 3))
        #expect(frame["d", "since"].int == 0)
        #expect(frame["d", "activities"][0]["details"].string == "Borderline")
        #expect(frame["d", "activities"][0]["created_at"].int != nil)
        #expect(!frame["d", "activities"][0]["assets"].exists)
        #expect(frame["d", "activities"][0]["timestamps", "start"].int == nil)

        // Backgrounding while buffering must not tear down the gateway as paused
        await service.sceneDidChange(active: false)
        #expect(await service.state == .connected)
        #expect(socket.closedCodes.isEmpty)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func cancelledBackgroundWaitTaskDoesNotExpirePauseGraceEarly() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig(
                pauseGraceForeground: .seconds(5),
                // Long, so a slow machine can't run it out before the checks
                pauseGraceBackground: .seconds(30),
                idleDisconnectDelay: .seconds(30)
            )
        )
        let prefs = DiscordPreferences(enabled: true, showWhenPaused: true)
        await service.update(track: DiscordTestHarness.sampleTrack(playing: true), preferences: prefs)
        let socket = try #require(await factory.nextSocket())
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await socket.nextSent(op: 2)
        socket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"bg1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))
        _ = await socket.nextSent(op: 3)

        // Pause and start a first background grace wait
        await service.update(track: DiscordTestHarness.sampleTrack(playing: false), preferences: prefs)
        let firstBg = Task { await service.sceneDidChange(active: false) }
        try? await Task.sleep(for: .milliseconds(30))

        // Overlapping background call cancels firstBg's waitTask, firstBg must not flush early
        let secondBg = Task { await service.sceneDidChange(active: false) }
        await firstBg.value
        #expect(await service.state == .connected, "cancelled waitTask must not expire pause grace early")
        #expect(socket.closedCodes.isEmpty)

        // Foregrounding before the remaining grace expires cancels secondBg cleanly
        await service.sceneDidChange(active: true)
        await secondBg.value
        #expect(await service.state == .connected)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func fatalFailurePreservedAcrossTrackChangesAndWatcherStopsWhenConnectedOrBackgrounded() async throws {
        // 1. Fatal 4010 is preserved when track changes
        let (fatalService, fatalFactory, _) = DiscordTestHarness.makeService()
        await fatalService.update(track: DiscordTestHarness.sampleTrack(id: "track111111"), preferences: DiscordPreferences(enabled: true))
        let fatalSock = try #require(await fatalFactory.nextSocket())
        fatalSock.failWithClose(4010)
        #expect(await DiscordTestHarness.waitForFailed(on: fatalService))
        await fatalService.update(track: DiscordTestHarness.sampleTrack(id: "track222222"), preferences: DiscordPreferences(enabled: true))
        try? await Task.sleep(for: .milliseconds(25))
        #expect(fatalFactory.urls.count == 1, "track advance must not retry after fatal close code")
        if case .failed = await fatalService.state {
            // Expected
        } else {
            Issue.record("Expected fatal failed state to remain after track change")
        }

        // 2. NWPathMonitor is stopped while connected, armed on foreground gaveUp, and stopped when backgrounded
        let (connService, connFactory, connWatcher) = DiscordTestHarness.makeService()
        await connService.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let s1 = try #require(await connFactory.nextSocket())
        s1.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await s1.nextSent(op: 2)
        s1.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"net1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: connService))
        #expect(!connWatcher.isRunning, "NWPathMonitor must stay stopped while connected")
        await connService.clearAndDisconnect()

        let (failService, _, failWatcher) = DiscordTestHarness.makeService(
            factory: DiscordTestHarness.FakeSocketFactory(failFirst: 3)
        )
        await failService.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        #expect(await DiscordTestHarness.waitForFailed(on: failService))
        #expect(failWatcher.isRunning, "NWPathMonitor stays armed in foreground after non-fatal gaveUp")
        await failService.sceneDidChange(active: false)
        #expect(!failWatcher.isRunning, "NWPathMonitor must stop in background after gaveUp")
        await failService.sceneDidChange(active: true)
        #expect(failWatcher.isRunning, "NWPathMonitor re-arms on foregrounding after non-fatal gaveUp")
        await failService.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func rollbackSignInClearsMatchingSessionWithoutTouchingNewerChallenge() async throws {
        let saved = Mutex<DiscordPresenceService.Session?>(nil)
        let exchangeCount = Mutex(0)
        let service = DiscordPresenceService(
            socketFactory: DiscordTestHarness.FakeSocketFactory(),
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            exchangeOAuth: { _, _, _ in
                let index = exchangeCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                return DiscordTokenResponse(accessToken: "acc.\(index)", refreshToken: "ref.\(index)", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            fetchUser: { token in
                DiscordUser(id: token == "acc.1" ? "1" : "2", username: token == "acc.1" ? "first" : "second")
            },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            config: DiscordTestHarness.fastConfig()
        )

        // Complete sign-in #1
        let req1 = try await service.beginSignIn()
        let cb1 = try #require(DiscordTestHarness.callbackURL(from: req1, code: "code1"))
        let user1 = try await service.completeSignIn(callbackURL: cb1)
        #expect(user1.username == "first")
        #expect(saved.withLock { $0?.accessToken } == "acc.1")

        // Mismatched state is a no-op
        await service.rollbackSignIn(state: "wrong-state")
        #expect(await service.user?.username == "first")
        #expect(saved.withLock { $0?.accessToken } == "acc.1")

        // Start sign-in #2, then roll back sign-in #1 -> clears #1 without wiping #2's pendingChallenge
        let req2 = try await service.beginSignIn()
        await service.rollbackSignIn(state: req1.state)
        #expect(await service.state == .signedOut)
        #expect(await service.user == nil)
        #expect(saved.withLock { $0 } == nil)

        // Sign-in #2 must still complete cleanly using its untouched pendingChallenge
        let cb2 = try #require(DiscordTestHarness.callbackURL(from: req2, code: "code2"))
        let user2 = try await service.completeSignIn(callbackURL: cb2)
        #expect(user2.username == "second")
        #expect(saved.withLock { $0?.accessToken } == "acc.2")
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func readyOnFreshConnectionClearsTransientFailureCooldownButKeepsRateLimit() async throws {
        // 1. Transient failure cooldown clears when READY lands on a fresh connection
        let failFactory = DiscordTestHarness.FakeSocketFactory()
        let failCalls = Mutex(0)
        let failAsked = DiscordTestHarness.AsyncQueue<String>()
        let failService = DiscordPresenceService(
            socketFactory: failFactory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { url, _ in
                failAsked.push(url)
                let call = failCalls.withLock { $0 += 1; return $0 }
                return call == 1 ? .failed : .resolved("mp:external/recovered")
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let art = "https://i.ytimg.com/vi/blip/hqdefault.jpg"
        let s1 = try await connect(failService, failFactory, track: DiscordTestHarness.sampleTrack(thumbnail: art))
        #expect(try await failAsked.next() == art)
        #expect(await retryIsWaiting(failService))

        // Close 1000 forces a fresh IDENTIFY to READY instead of RESUME
        s1.failWithClose(1000)
        let s2 = try #require(await failFactory.nextSocket())
        s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await s2.nextSent(op: 2)
        s2.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"fresh1"}}"#)
        #expect(try await failAsked.next() == art, "fresh READY must clear a transient failure cooldown")
        let recovered = try #require(await s2.nextSent(op: 3))
        #expect(recovered["d", "activities"][0]["assets", "large_image"].string == "mp:external/recovered")
        await failService.clearAndDisconnect()

        // 2. Rate-limit cooldown stays intact even after a fresh READY
        let limitFactory = DiscordTestHarness.FakeSocketFactory()
        let limitCalls = Mutex(0)
        let limitAsked = DiscordTestHarness.AsyncQueue<String>()
        let limitService = DiscordPresenceService(
            socketFactory: limitFactory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            lookUpAsset: { url, _ in
                limitAsked.push(url)
                limitCalls.withLock { $0 += 1 }
                return .rateLimited(.seconds(120))
            },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let r1 = try await connect(limitService, limitFactory, track: DiscordTestHarness.sampleTrack(thumbnail: art))
        #expect(try await limitAsked.next() == art)
        #expect(await retryIsWaiting(limitService))

        r1.failWithClose(1000)
        let r2 = try #require(await limitFactory.nextSocket())
        r2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await r2.nextSent(op: 2)
        r2.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"fresh2"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: limitService))
        #expect(await retryIsWaiting(limitService))
        let totalLimitCalls = limitCalls.withLock { $0 }
        #expect(totalLimitCalls == 1, "fresh READY must not bypass an active rate-limit cooldown")
        await limitService.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func secondUnauthorisedAfterUsedRefreshStaysTransientInsteadOfRefusing() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let asked = DiscordTestHarness.AsyncQueue<String>()
        let refreshes = Mutex(0)
        let firstArt = "https://i.ytimg.com/vi/first401/hqdefault.jpg"
        let secondArt = "https://i.ytimg.com/vi/second401/hqdefault.jpg"
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in
                refreshes.withLock { $0 += 1 }
                return DiscordTokenResponse(accessToken: "new.tok", refreshToken: "ref.2", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            lookUpAsset: { url, token in
                asked.push("\(token) \(url)")
                if url == firstArt {
                    return token == "new.tok" ? .resolved("mp:external/first") : .unauthorised
                }
                return .unauthorised
            },
            loadSession: { DiscordTestHarness.sampleSession(accessToken: "old.tok", refreshToken: "ref.1") },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(thumbnail: firstArt))
        #expect(try await asked.next() == "old.tok \(firstArt)")
        #expect(try await asked.next() == "new.tok \(firstArt)")
        let firstFrame = try #require(await socket.nextSent(op: 3))
        #expect(firstFrame["d", "activities"][0]["assets", "large_image"].string == "mp:external/first")
        #expect(await service.assetCache.usedRefresh)

        // A later 401 after usedRefresh is spent must stay transient rather than disabling artwork permanently
        await service.update(
            track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", title: "Later", thumbnail: secondArt),
            preferences: DiscordPreferences(enabled: true)
        )
        #expect(try await asked.next() == "new.tok \(secondArt)")
        #expect(await retryIsWaiting(service))
        #expect(await service.assetCache.refused == false)
        let refreshCount = refreshes.withLock { $0 }
        #expect(refreshCount == 1)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func sceneDidChangeRespectsMaxPauseWaitCap() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig(pauseGraceForeground: .seconds(30), pauseGraceBackground: .seconds(15))
        )
        let prefs = DiscordPreferences(enabled: true, showWhenPaused: true)
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(playing: true))
        _ = await socket.nextSent(op: 3)
        await service.update(track: DiscordTestHarness.sampleTrack(playing: false), preferences: prefs)

        let started = ContinuousClock.now
        await service.sceneDidChange(active: false, maxPauseWait: .milliseconds(30))
        #expect(ContinuousClock.now - started < .milliseconds(500), "must flush before background assertion expires")
        #expect(await service.state == .idle)
        #expect(socket.closedCodes.contains(1000))
    }
}
