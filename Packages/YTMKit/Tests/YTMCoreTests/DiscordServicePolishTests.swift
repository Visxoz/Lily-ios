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
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(position: 30, capturedAt: captured))

        let first = try #require(await socket.nextSent(op: 3))
        let expectedStart: Int64 = (1_700_000_000 - 30) * 1000
        #expect(first["d", "activities"][0]["timestamps", "start"].int == Int(expectedStart))

        // Advance wall clock by 2 minutes and trigger applyLatestState via Settings visibility
        wallClock.withLock { $0 = $0.addingTimeInterval(120) }
        await service.setSettingsVisible(true)
        await service.settingsTask?.value
        #expect(await DiscordTestHarness.settled(service))
        #expect(socket.sentOp3Count == 1, "invariant timestamp must not drift or trigger a duplicate op 3")
        let desired = await service.desiredActivity
        #expect(desired?.startTimestamp == expectedStart)
        await service.clearAndDisconnect()
    }

    func connect(_ service: DiscordPresenceService, _ factory: DiscordTestHarness.FakeSocketFactory, track: DiscordTrack) async throws -> DiscordTestHarness.FakeSocket {
        await service.update(track: track, preferences: DiscordPreferences(enabled: true))
        let socket = try #require(await factory.nextSocket())
        await DiscordTestHarness.finishHandshake(on: socket, of: service)
        return socket
    }

    @Test(.timeLimit(.minutes(1))) func scopedSendingPresenceSocketIDSurvivesStalledReconnect() async throws {
        let sendBlocked = DiscordTestHarness.AsyncQueue<Void>()
        let releaseStalledSend = DiscordTestHarness.AsyncQueue<Void>()
        let (service, factory, _) = DiscordTestHarness.makeService()
        let s1 = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(id: "aaaaaaaaaaa", title: "Track One"))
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
        #expect(await DiscordTestHarness.waitForFailed(on: preService), "Expected failed state after 3 pre-READY 4000 closes")
        #expect(ContinuousClock.now - preStart >= .milliseconds(25), "pre-READY 4000 must sleep minBackoff")
        await preService.clearAndDisconnect()

        // 2. Post-READY repeated 4000s back off instead of spinning at 0 ms
        let (postService, postFactory, _) = DiscordTestHarness.makeService()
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
            let (service, factory, _) = DiscordTestHarness.makeService()
            await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
            let s1 = try #require(await factory.nextSocket())
            await DiscordTestHarness.finishHandshake(on: s1, of: service, ready: #"{"op":0,"s":5,"t":"READY","d":{"session_id":"res1","resume_gateway_url":"wss://r.discord.gg"}}"#)
            _ = await s1.nextSent(op: 3)

            s1.failWithClose(closeCode)
            let s2 = try #require(await factory.nextSocket())
            #expect(factory.urls.last?.absoluteString == DiscordGateway.defaultURL?.absoluteString)
            s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
            _ = try #require(await s2.nextSent(op: 2))
            await service.clearAndDisconnect()
        }
    }

    @Test(.timeLimit(.minutes(1))) func bufferingStaysEligibleWithoutTimestampsInBackground() async throws {
        let (service, factory, _) = DiscordTestHarness.makeService()
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(playing: true, buffering: true))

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
        let (service, factory, _) = DiscordTestHarness.makeService(config: DiscordTestHarness.fastConfig(
            pauseGraceForeground: .seconds(5),
            // Long, so a slow machine can't run it out before the checks
            pauseGraceBackground: .seconds(30),
            idleDisconnectDelay: .seconds(30)
        ))
        let prefs = DiscordPreferences(enabled: true, showWhenPaused: true)
        let socket = try await connect(service, factory, track: DiscordTestHarness.sampleTrack(playing: true))
        _ = await socket.nextSent(op: 3)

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
        let (fatalService, fatalFactory, fatalWatcher) = DiscordTestHarness.makeService()
        await fatalService.update(track: DiscordTestHarness.sampleTrack(id: "track111111"), preferences: DiscordPreferences(enabled: true))
        let fatalSock = try #require(await fatalFactory.nextSocket())
        fatalSock.failWithClose(4010)
        #expect(await DiscordTestHarness.waitForFailed(on: fatalService))
        #expect(!fatalWatcher.isRunning, "a fatal close code stops watching the network")
        await fatalService.update(track: DiscordTestHarness.sampleTrack(id: "track222222"), preferences: DiscordPreferences(enabled: true))
        await fatalService.applyLatestState()
        #expect(await fatalService.gatewayTask == nil)
        #expect(fatalFactory.urls.count == 1, "track advance must not retry after fatal close code")
        #expect(await DiscordTestHarness.waitForFailed(on: fatalService))

        let (connService, connFactory, connWatcher) = DiscordTestHarness.makeService()
        _ = try await connect(connService, connFactory, track: DiscordTestHarness.sampleTrack())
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
                DiscordUser(
                    id: token == "acc.1" ? "1" : "2", username: token == "acc.1" ? "first" : "second", globalName: nil, avatar: nil
                )
            },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            config: DiscordTestHarness.fastConfig()
        )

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
        await DiscordTestHarness.finishHandshake(on: r2, of: limitService)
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
        let (service, factory, _) = DiscordTestHarness.makeService(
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
