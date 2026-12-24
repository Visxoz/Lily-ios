import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct DiscordPresenceServiceEdgeTests {
    /// Answers with HELLO, takes the Identify, sends READY and waits until the service is connected
    private func finishHandshake(
        on socket: DiscordTestHarness.FakeSocket, of service: DiscordPresenceService, heartbeat: Int = 5000,
        ready: String = #"{"op":0,"s":1,"t":"READY","d":{"session_id":"ok"}}"#
    ) async {
        socket.push(#"{"op":10,"d":{"heartbeat_interval":\#(heartbeat)}}"#)
        _ = await socket.nextSent(op: 2)
        socket.push(ready)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))
    }

    @Test(.timeLimit(.minutes(1))) func op9ResumableClosesNon1000AndSendsResume() async throws {
        let (service, factory, _) = DiscordTestHarness.makeService()
        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let s1 = try #require(await factory.nextSocket())
        await finishHandshake(on: s1, of: service, ready: #"{"op":0,"s":4,"t":"READY","d":{"session_id":"resumable1","resume_gateway_url":"wss://r.discord.gg"}}"#)
        _ = await s1.nextSent(op: 3)

        s1.push(#"{"op":9,"d":true}"#)
        let s2 = try #require(await factory.nextSocket())
        #expect(s1.closedCodes.contains(4000))
        #expect(!s1.closedCodes.contains(1000))
        s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let resume = try #require(await s2.nextSent(op: 6))
        #expect(resume["d", "session_id"].string == "resumable1")
        #expect(resume["d", "seq"].int == 4)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func closesSoonAfterReadyBackOffAndGiveUpWhileStableSessionsReconnect() async throws {
        let clock = Mutex(ContinuousClock.now)
        func connectThenClose(
            _ factory: DiscordTestHarness.FakeSocketFactory, _ service: DiscordPresenceService, advancingClock advance: () -> Void
        ) async throws {
            let socket = try #require(await factory.nextSocket())
            await finishHandshake(on: socket, of: service)
            _ = await socket.nextSent(op: 3)
            advance()
            socket.failWithClose(4001)
        }

        // 1. A close that recurs right after each READY counts towards give-up instead of looping
        let flapFactory = DiscordTestHarness.FakeSocketFactory()
        let flapService = DiscordPresenceService(
            socketFactory: flapFactory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            monotonicNow: { clock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig(stableConnection: .seconds(10))
        )
        await flapService.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        for _ in 0..<3 {
            try await connectThenClose(flapFactory, flapService) { clock.withLock { $0 += .seconds(1) } }
        }
        guard await DiscordTestHarness.waitForFailed(on: flapService) else {
            Issue.record("Expected give-up after repeated short-lived sessions")
            return
        }
        #expect(flapFactory.urls.count == 3)

        // 2. Sessions that outlive the stability period reset the counters and keep reconnecting
        let stableFactory = DiscordTestHarness.FakeSocketFactory()
        let stableService = DiscordPresenceService(
            socketFactory: stableFactory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            monotonicNow: { clock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig(stableConnection: .seconds(10))
        )
        await stableService.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        for _ in 0..<4 {
            try await connectThenClose(stableFactory, stableService) { clock.withLock { $0 += .seconds(11) } }
        }
        _ = try #require(await stableFactory.nextSocket())
        #expect(stableFactory.urls.count == 5)
        await stableService.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func deadResumeURLFallsBackToDefaultGatewayAndIdentify() async throws {
        let (service, factory, _) = DiscordTestHarness.makeService(factory: DiscordTestHarness.FakeSocketFactory(failHostPrefix: "dead-resume"))
        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let s1 = try #require(await factory.nextSocket())
        await finishHandshake(on: s1, of: service, ready: #"{"op":0,"s":5,"t":"READY","d":{"session_id":"dead1","resume_gateway_url":"wss://dead-resume.discord.gg"}}"#)
        _ = await s1.nextSent(op: 3)

        // Trigger reconnect to dead resume URL -> connect fails -> clears resumeState -> next attempt uses defaultURL + Identify
        s1.push(#"{"op":7}"#)
        let s2 = try #require(await factory.nextSocket())
        #expect(factory.urls.contains { $0.host() == "dead-resume.discord.gg" })
        #expect(factory.urls.last?.absoluteString == DiscordGateway.defaultURL?.absoluteString)
        s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = try #require(await s2.nextSent(op: 2))
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func handshakeTimeoutDropsSilentSocketAndReconnects() async throws {
        let (service, factory, _) = DiscordTestHarness.makeService(config: DiscordTestHarness.fastConfig(handshakeTimeout: .milliseconds(50)))
        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let s1 = try #require(await factory.nextSocket())
        // Server never sends HELLO -> handshake timeout closes s1 and spawns s2
        let s2 = try #require(await factory.nextSocket())
        #expect(s1.closedCodes.contains(4000))
        await finishHandshake(on: s2, of: service)
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func enabledFalseDisconnectsImmediatelyAndToggleOnRecoversFromGaveUp() async throws {
        // Immediate disconnect on enabled = false despite long idleDisconnectDelay
        let (service, factory, _) = DiscordTestHarness.makeService(config: DiscordTestHarness.fastConfig(idleDisconnectDelay: .seconds(30)))
        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let s1 = try #require(await factory.nextSocket())
        await finishHandshake(on: s1, of: service)
        _ = await s1.nextSent(op: 3)

        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: false))
        #expect(await DiscordTestHarness.waitForState(.idle, on: service, timeout: .milliseconds(500)))
        // The socket closes just after the state turns idle
        #expect(await DiscordTestHarness.waitUntil { s1.closedCodes.contains(1000) })

        // Toggling enabled OFF -> ON on the same track recovers from gaveUp
        let (failingService, failingFactory, _) = DiscordTestHarness.makeService(factory: DiscordTestHarness.FakeSocketFactory(failFirst: 3))
        let sameTrack = DiscordTestHarness.sampleTrack()
        await failingService.update(track: sameTrack, preferences: DiscordPreferences(enabled: true))
        guard await DiscordTestHarness.waitForFailed(on: failingService) else {
            Issue.record("Expected failed state")
            return
        }
        await failingService.update(track: sameTrack, preferences: DiscordPreferences(enabled: false))
        #expect(await DiscordTestHarness.waitForState(.idle, on: failingService))
        await failingService.update(track: sameTrack, preferences: DiscordPreferences(enabled: true))
        let recovered = try #require(await failingFactory.nextSocket())
        await finishHandshake(on: recovered, of: failingService)
        await failingService.clearAndDisconnect()

        // Network recovery also wakes a non-fatal gaveUp session automatically
        let (offlineService, offlineFactory, offlineWatcher) = DiscordTestHarness.makeService(factory: DiscordTestHarness.FakeSocketFactory(failFirst: 3))
        await offlineService.update(track: sameTrack, preferences: DiscordPreferences(enabled: true))
        #expect(await DiscordTestHarness.waitForFailed(on: offlineService))
        offlineWatcher.triggerAvailable()
        let autoRecovered = try #require(await offlineFactory.nextSocket())
        await finishHandshake(on: autoRecovered, of: offlineService)
        await offlineService.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func pauseGracePreservesPausedSinceAndBackgroundFlushesBeforeReturning() async throws {
        let clock = Mutex(ContinuousClock.now)
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            monotonicNow: { clock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig(
                pauseGraceForeground: .seconds(30),
                pauseGraceBackground: .seconds(10),
                idleDisconnectDelay: .seconds(30)
            )
        )
        let prefs = DiscordPreferences(enabled: true, showWhenPaused: true)
        await service.update(track: DiscordTestHarness.sampleTrack(playing: true), preferences: prefs)
        let s1 = try #require(await factory.nextSocket())
        // Longer than the clock jump below, so the heartbeat never looks stale
        await finishHandshake(on: s1, of: service, heartbeat: 45000)
        _ = await s1.nextSent(op: 3)

        // Pause, use up all but 35 ms of the background grace, then tweak a preference (must not reset pausedSince)
        await service.update(track: DiscordTestHarness.sampleTrack(playing: false), preferences: prefs)
        clock.withLock { $0 += .milliseconds(9_965) }
        let tweaked = DiscordPreferences(enabled: true, showWhenPaused: true, showButton: false)
        await service.update(track: DiscordTestHarness.sampleTrack(playing: false), preferences: tweaked)

        // Backgrounding waits only the remaining background grace and flushes clear-and-disconnect before returning
        let bgStarted = ContinuousClock.now
        await service.sceneDidChange(active: false)
        let elapsed = ContinuousClock.now - bgStarted
        #expect(elapsed < .seconds(2), "must not reset pausedSince or wait 30 s idle delay")
        #expect(await service.state == .idle)
        #expect(s1.closedCodes.contains(1000))
    }

    @Test(.timeLimit(.minutes(1))) func sceneActiveReconnectsStaleHeartbeat() async throws {
        let clock = Mutex(ContinuousClock.now)
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            monotonicNow: { clock.withLock { $0 } },
            config: DiscordTestHarness.fastConfig()
        )
        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let s1 = try #require(await factory.nextSocket())
        await finishHandshake(on: s1, of: service, ready: #"{"op":0,"s":1,"t":"READY","d":{"session_id":"stale1"}}"#)
        _ = await s1.nextSent(op: 3)

        // Jump monotonic clock well past interval + ackGrace and foreground
        clock.withLock { $0 += .seconds(60) }
        await service.sceneDidChange(active: true)

        let s2 = try #require(await factory.nextSocket())
        #expect(s1.closedCodes.contains(4000))
        s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let resume = try #require(await s2.nextSent(op: 6))
        #expect(resume["d", "session_id"].string == "stale1")
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func reentrancyUpdateDuringSendSignOutDuringSignInAndResumeDuringClearAndDisconnect() async throws {
        // 1. update() arriving while sendPresenceNow is awaiting socket.send must not drop the newer track
        let sendEntered = DiscordTestHarness.AsyncQueue<Void>()
        let releaseSend = DiscordTestHarness.AsyncQueue<Void>()
        let firstOp3Blocked = Mutex(false)
        let (service, factory, _) = DiscordTestHarness.makeService()
        await service.update(track: DiscordTestHarness.sampleTrack(id: "aaaaaaaaaaa", title: "Track A"), preferences: DiscordPreferences(enabled: true))
        let s1 = try #require(await factory.nextSocket())
        s1.setSendHook { text in
            guard let json = try? JSON(data: Data(text.utf8)), json["op"].int == 3 else { return }
            let shouldBlock = firstOp3Blocked.withLock { blocked -> Bool in
                guard !blocked else { return false }
                blocked = true
                return true
            }
            if shouldBlock {
                sendEntered.push(())
                _ = try? await releaseSend.next()
            }
        }
        await finishHandshake(on: s1, of: service)
        try await sendEntered.next()

        // While Track A's op 3 is mid-flight, switch to Track B
        await service.update(track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", title: "Track B"), preferences: DiscordPreferences(enabled: true))
        try? await Task.sleep(for: .milliseconds(20))
        releaseSend.push(())

        let firstSent = try #require(await s1.nextSent(op: 3))
        #expect(firstSent["d", "activities"][0]["details"].string == "Track A")
        let secondSent = try #require(await s1.nextSent(op: 3))
        #expect(secondSent["d", "activities"][0]["details"].string == "Track B")
        await service.clearAndDisconnect()

        // 2. signOut() during in-flight completeSignIn() cancels signIn and leaves session signed out
        let exchangeEntered = DiscordTestHarness.AsyncQueue<Void>()
        let releaseExchange = DiscordTestHarness.AsyncQueue<Void>()
        let saved = Mutex<DiscordPresenceService.Session?>(nil)
        let authService = DiscordPresenceService(
            socketFactory: DiscordTestHarness.FakeSocketFactory(),
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            exchangeOAuth: { _, _, _ in
                exchangeEntered.push(())
                _ = try? await releaseExchange.next()
                return DiscordTokenResponse(accessToken: "acc.1", refreshToken: "ref.1", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            fetchUser: { _ in DiscordTestHarness.sampleUser() },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            config: DiscordTestHarness.fastConfig()
        )
        let request = try await authService.beginSignIn()
        let callback = try #require(DiscordTestHarness.callbackURL(from: request))
        let signInTask = Task { try await authService.completeSignIn(callbackURL: callback) }
        try await exchangeEntered.next()
        await authService.signOut()
        releaseExchange.push(())
        do {
            _ = try await signInTask.value
            Issue.record("Expected signIn to be cancelled by concurrent signOut")
        } catch is CancellationError {}
        #expect(await authService.state == .signedOut)
        #expect(saved.withLock { $0 } == nil)

        // 3. update(playing: true) during clearAndDisconnect()'s clear send keeps the new connection
        let clearEntered = DiscordTestHarness.AsyncQueue<Void>()
        let releaseClear = DiscordTestHarness.AsyncQueue<Void>()
        let (resumeService, resumeFactory, _) = DiscordTestHarness.makeService()
        await resumeService.update(track: DiscordTestHarness.sampleTrack(playing: true), preferences: DiscordPreferences(enabled: true))
        let oldSocket = try #require(await resumeFactory.nextSocket())
        await finishHandshake(on: oldSocket, of: resumeService)
        _ = await oldSocket.nextSent(op: 3)

        // Hook clear frame on oldSocket and trigger clearAndDisconnect while resuming playback mid-flight
        oldSocket.setSendHook { text in
            guard let json = try? JSON(data: Data(text.utf8)),
                  json["op"].int == 3,
                  json["d", "activities"].array.isEmpty
            else { return }
            clearEntered.push(())
            _ = try? await releaseClear.next()
        }
        let disconnectTask = Task { await resumeService.clearAndDisconnect() }
        try await clearEntered.next()

        // Playback resumes while oldSocket's clear frame is still sending
        await resumeService.update(track: DiscordTestHarness.sampleTrack(playing: true), preferences: DiscordPreferences(enabled: true))
        let newSocket = try #require(await resumeFactory.nextSocket())
        await finishHandshake(on: newSocket, of: resumeService, heartbeat: 2000)

        // Finishing the old clear-and-disconnect must not tear down newSocket
        releaseClear.push(())
        await disconnectTask.value
        #expect(await resumeService.state == .connected)
        #expect(newSocket.closedCodes.isEmpty)
        #expect(await newSocket.nextSent(op: 1) != nil, "the old run leaves the new heartbeat going")
        await resumeService.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func aFrameLandingDuringSignOutDoesNotReconnect() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let clearEntered = DiscordTestHarness.AsyncQueue<Void>()
        let releaseClear = DiscordTestHarness.AsyncQueue<Void>()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            revokeOAuth: { _ in },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig(shutdownTimeout: .seconds(10))
        )
        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let socket = try #require(await factory.nextSocket())
        await finishHandshake(on: socket, of: service)
        _ = await socket.nextSent(op: 3)
        #expect(await DiscordTestHarness.settled(service))

        socket.setSendHook { _ in
            clearEntered.push(())
            _ = try? await releaseClear.next()
        }
        let signOut = Task { await service.signOut() }
        try await clearEntered.next()
        socket.push(#"{"op":0,"s":2,"t":"RESUMED"}"#)
        #expect(await !DiscordTestHarness.waitForState(.connected, on: service, timeout: .milliseconds(200)))
        releaseClear.push(())
        await signOut.value
        #expect(await service.state == .signedOut)
    }
}
