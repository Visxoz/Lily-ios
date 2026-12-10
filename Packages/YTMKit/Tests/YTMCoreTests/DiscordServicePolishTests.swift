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

    @Test(.timeLimit(.minutes(1))) func resolvesSameAlbumArtworkAfterTrackSkip() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let fetchStarted = DiscordTestHarness.AsyncQueue<Void>()
        let releaseAsset = DiscordTestHarness.AsyncQueue<String>()
        let cache = DiscordAssetCache(fetcher: { _, _ in
            fetchStarted.push(())
            guard let resolved = try? await releaseAsset.next() else { return .failed }
            return .resolved(resolved)
        })
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            assetCache: cache,
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let sharedArt = "https://i.ytimg.com/vi/sharedalbum/hqdefault.jpg"
        await service.update(
            track: DiscordTestHarness.sampleTrack(id: "aaaaaaaaaaa", title: "Song 1", thumbnail: sharedArt),
            preferences: DiscordPreferences(enabled: true)
        )
        let socket = try #require(await factory.nextSocket())
        try await fetchStarted.next()
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await socket.nextSent(op: 2)
        socket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"alb1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))
        _ = await socket.nextSent(op: 3)

        // Skip to Song 2 on the same album while artwork lookup is still in flight
        await service.update(
            track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", title: "Song 2", thumbnail: sharedArt),
            preferences: DiscordPreferences(enabled: true)
        )
        let song2Text = try #require(await socket.nextSent(op: 3))
        #expect(song2Text["d", "activities"][0]["details"].string == "Song 2")
        #expect(song2Text["d", "activities"][0]["assets", "large_image"].string == nil)

        // When the in-flight lookup resolves, Song 2 must still receive the album art
        releaseAsset.push("mp:external/shared-album-art")
        let song2Art = try #require(await socket.nextSent(op: 3))
        #expect(song2Art["d", "activities"][0]["details"].string == "Song 2")
        #expect(song2Art["d", "activities"][0]["assets", "large_image"].string == "mp:external/shared-album-art")
        await service.clearAndDisconnect()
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

    @Test(.timeLimit(.minutes(1))) func boundedArtworkWaitSendsOnceOnFastHitAndFallsBackOnSlowTimeout() async throws {
        // 1. Fast artwork hit within assetResolveTimeout sends only 1 op 3 frame with artwork included
        let fastFactory = DiscordTestHarness.FakeSocketFactory()
        let fastCache = DiscordAssetCache(fetcher: { _, _ in
            try? await Task.sleep(for: .milliseconds(15))
            return .resolved("mp:external/fast-hit")
        })
        let fastService = DiscordPresenceService(
            socketFactory: fastFactory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            assetCache: fastCache,
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig(assetResolveTimeout: .milliseconds(300))
        )
        await fastService.update(
            track: DiscordTestHarness.sampleTrack(thumbnail: "https://i.ytimg.com/vi/fast/hqdefault.jpg"),
            preferences: DiscordPreferences(enabled: true)
        )
        let fastSocket = try #require(await fastFactory.nextSocket())
        fastSocket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await fastSocket.nextSent(op: 2)
        fastSocket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"fast1"}}"#)
        let onlyFrame = try #require(await fastSocket.nextSent(op: 3))
        #expect(onlyFrame["d", "activities"][0]["assets", "large_image"].string == "mp:external/fast-hit")
        try? await Task.sleep(for: .milliseconds(40))
        #expect(fastSocket.sentOp3Count == 1)
        await fastService.clearAndDisconnect()

        // 2. Slow artwork exceeding assetResolveTimeout sends text first without cancelling fetch, then artwork
        let slowFactory = DiscordTestHarness.FakeSocketFactory()
        let releaseSlow = DiscordTestHarness.AsyncQueue<String>()
        let slowCancelled = Mutex(false)
        let slowCache = DiscordAssetCache(fetcher: { _, _ in
            if Task.isCancelled { slowCancelled.withLock { $0 = true } }
            guard let resolved = try? await releaseSlow.next() else { return .failed }
            if Task.isCancelled { slowCancelled.withLock { $0 = true } }
            return .resolved(resolved)
        })
        let slowService = DiscordPresenceService(
            socketFactory: slowFactory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            assetCache: slowCache,
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig(assetResolveTimeout: .milliseconds(40))
        )
        await slowService.update(
            track: DiscordTestHarness.sampleTrack(thumbnail: "https://i.ytimg.com/vi/slow/hqdefault.jpg"),
            preferences: DiscordPreferences(enabled: true)
        )
        let slowSocket = try #require(await slowFactory.nextSocket())
        slowSocket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await slowSocket.nextSent(op: 2)
        slowSocket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"slow1"}}"#)

        let textFirst = try #require(await slowSocket.nextSent(op: 3))
        #expect(textFirst["d", "activities"][0]["assets", "large_image"].string == nil)
        #expect(!slowCancelled.withLock { $0 })

        releaseSlow.push("mp:external/slow-hit")
        let artSecond = try #require(await slowSocket.nextSent(op: 3))
        #expect(artSecond["d", "activities"][0]["assets", "large_image"].string == "mp:external/slow-hit")
        await slowService.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func closeCode4000BacksOffPreAndPostReady() async throws {
        // 1. Pre-READY 4000 backs off with minBackoff and stops after maxPreReadyFailures
        let preFactory = DiscordTestHarness.FakeSocketFactory()
        let preService = DiscordPresenceService(
            socketFactory: preFactory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        let preStart = ContinuousClock.now
        await preService.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        for _ in 0..<3 {
            let sock = try #require(await preFactory.nextSocket())
            sock.failWithClose(4000)
        }
        let preDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < preDeadline {
            if case .failed = await preService.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = await preService.state else {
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
                pauseGraceBackground: .milliseconds(250),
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

        // Overlapping background call cancels firstBg's waitTask; firstBg must not flush early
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
        let fatalFactory = DiscordTestHarness.FakeSocketFactory()
        let fatalService = DiscordPresenceService(
            socketFactory: fatalFactory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        await fatalService.update(track: DiscordTestHarness.sampleTrack(id: "track111111"), preferences: DiscordPreferences(enabled: true))
        let fatalSock = try #require(await fatalFactory.nextSocket())
        fatalSock.failWithClose(4010)
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if case .failed = await fatalService.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        await fatalService.update(track: DiscordTestHarness.sampleTrack(id: "track222222"), preferences: DiscordPreferences(enabled: true))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(fatalFactory.urls.count == 1, "track advance must not retry after fatal close code")
        if case .failed = await fatalService.state {
            // Expected
        } else {
            Issue.record("Expected fatal failed state to remain after track change")
        }

        // 2. NWPathMonitor is stopped while connected, armed on foreground gaveUp, and stopped when backgrounded
        let connFactory = DiscordTestHarness.FakeSocketFactory()
        let connWatcher = DiscordTestHarness.FakeNetworkWatcher()
        let connService = DiscordPresenceService(
            socketFactory: connFactory,
            networkWatcher: connWatcher,
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        await connService.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let s1 = try #require(await connFactory.nextSocket())
        s1.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await s1.nextSent(op: 2)
        s1.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"net1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: connService))
        #expect(!connWatcher.isRunning, "NWPathMonitor must stay stopped while connected")
        await connService.clearAndDisconnect()

        let failFactory = DiscordTestHarness.FakeSocketFactory(failFirst: 3)
        let failWatcher = DiscordTestHarness.FakeNetworkWatcher()
        let failService = DiscordPresenceService(
            socketFactory: failFactory,
            networkWatcher: failWatcher,
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        await failService.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let failDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < failDeadline {
            if case .failed = await failService.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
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
}
