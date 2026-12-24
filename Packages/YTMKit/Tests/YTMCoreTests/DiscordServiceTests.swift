import Foundation
import Synchronization
import Testing
@testable import YTMCore

/// Shared fakes and helpers for DiscordPresenceService tests
enum DiscordTestHarness {
    /// Strict FIFO queue with synchronous pushes and cancellation-free resumes outside the lock
    final class AsyncQueue<Element: Sendable>: Sendable {
        private struct State: Sendable {
            var buffer: [Result<Element, any Error>] = []
            var waiters: [CheckedContinuation<Element, any Error>] = []
            var terminalError: (any Error)?
        }

        private let state = Mutex(State())

        func push(_ value: Element) {
            let waiter = state.withLock { state -> CheckedContinuation<Element, any Error>? in
                guard state.terminalError == nil else { return nil }
                if !state.waiters.isEmpty { return state.waiters.removeFirst() }
                state.buffer.append(.success(value))
                return nil
            }
            waiter?.resume(returning: value)
        }

        func finish(throwing error: any Error) {
            let pending = state.withLock { state -> [CheckedContinuation<Element, any Error>] in
                guard state.terminalError == nil else { return [] }
                state.terminalError = error
                if !state.waiters.isEmpty {
                    let list = state.waiters
                    state.waiters.removeAll()
                    return list
                }
                state.buffer.append(.failure(error))
                return []
            }
            for waiter in pending { waiter.resume(throwing: error) }
        }

        func next() async throws -> Element {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = state.withLock { state -> Result<Element, any Error>? in
                    if !state.buffer.isEmpty { return state.buffer.removeFirst() }
                    if let error = state.terminalError { return .failure(error) }
                    state.waiters.append(continuation)
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        }
    }

    final class FakeSocket: DiscordSocket {
        private struct State: Sendable {
            var closedCodes: [Int] = []
            var sentTexts: [String] = []
            var sendHook: (@Sendable (String) async throws -> Void)?
        }

        private let state = Mutex(State())
        private let inbound = AsyncQueue<DiscordSocketMessage>()
        private let sent = AsyncQueue<String>()

        func setSendHook(_ hook: (@Sendable (String) async throws -> Void)?) {
            state.withLock { $0.sendHook = hook }
        }

        func send(_ text: String) async throws {
            let hook = state.withLock { $0.sendHook }
            if let hook { try await hook(text) }
            state.withLock { $0.sentTexts.append(text) }
            sent.push(text)
        }

        func receive() async throws -> DiscordSocketMessage {
            try await inbound.next()
        }

        func close(code: Int) {
            state.withLock { $0.closedCodes.append(code) }
            failWithClose(code)
        }

        func push(_ text: String) {
            inbound.push(.text(text))
        }

        /// Ends `sent` too, or a test awaiting a frame the service never got to send would wait forever
        func failWithClose(_ code: Int) {
            inbound.finish(throwing: DiscordSocketClose(code: code))
            sent.finish(throwing: DiscordSocketClose(code: code))
        }

        func nextSent(op: Int) async -> JSON? {
            while let text = try? await sent.next() {
                if let json = try? JSON(data: Data(text.utf8)), json["op"].int == op {
                    return json
                }
            }
            return nil
        }

        var closedCodes: [Int] { state.withLock { $0.closedCodes } }

        var sentOp3Count: Int {
            state.withLock { state in
                state.sentTexts.reduce(0) { count, text in
                    let isOp3 = (try? JSON(data: Data(text.utf8)))?["op"].int == 3
                    return count + (isOp3 ? 1 : 0)
                }
            }
        }
    }

    final class FakeSocketFactory: DiscordSocketFactory {
        private struct State: Sendable {
            var urls: [URL] = []
            var failRemaining = 0
            var failHostPrefix: String?
        }

        private let state = Mutex(State())
        private let created = AsyncQueue<FakeSocket>()

        init(failFirst: Int = 0, failHostPrefix: String? = nil) {
            state.withLock {
                $0.failRemaining = failFirst
                $0.failHostPrefix = failHostPrefix
            }
        }

        func connect(to url: URL) throws -> any DiscordSocket {
            let shouldFail = state.withLock { state -> Bool in
                state.urls.append(url)
                if let prefix = state.failHostPrefix, url.host()?.hasPrefix(prefix) == true {
                    return true
                }
                if state.failRemaining > 0 {
                    state.failRemaining -= 1
                    return true
                }
                return false
            }
            if shouldFail { throw URLError(.cannotConnectToHost) }
            let socket = FakeSocket()
            created.push(socket)
            return socket
        }

        func nextSocket() async -> FakeSocket? {
            try? await created.next()
        }

        var urls: [URL] { state.withLock { $0.urls } }
    }

    final class FakeNetworkWatcher: DiscordNetworkWatching {
        private struct State: Sendable {
            var starts = 0
            var stops = 0
            var running = false
            var handler: (@Sendable () -> Void)?
        }

        private let state = Mutex(State())

        func start(onAvailable: @escaping @Sendable () -> Void) {
            state.withLock { state in
                state.starts += 1
                state.running = true
                state.handler = onAvailable
            }
        }

        func stop() {
            state.withLock { state in
                state.stops += 1
                state.running = false
                state.handler = nil
            }
        }

        func triggerAvailable() {
            let handler = state.withLock { $0.handler }
            handler?()
        }

        var isRunning: Bool { state.withLock { $0.running } }
    }

    static func fastConfig(
        handshakeTimeout: Duration = .seconds(2),
        rateLimitCooldown: Duration = .milliseconds(40),
        pauseGraceForeground: Duration = .milliseconds(80),
        pauseGraceBackground: Duration = .milliseconds(40),
        idleDisconnectDelay: Duration = .milliseconds(40),
        shutdownTimeout: Duration = .milliseconds(300),
        refreshBuffer: Duration = .seconds(3600),
        minSendInterval: Duration = .milliseconds(10),
        stableConnection: Duration = .zero
    ) -> DiscordPresenceService.Config {
        DiscordPresenceService.Config(
            debounce: .zero,
            minSendInterval: minSendInterval,
            pauseGraceForeground: pauseGraceForeground,
            pauseGraceBackground: pauseGraceBackground,
            idleDisconnectDelay: idleDisconnectDelay,
            handshakeTimeout: handshakeTimeout,
            ackGrace: .milliseconds(60),
            rateLimitCooldown: rateLimitCooldown,
            minBackoff: .milliseconds(15),
            maxBackoff: .milliseconds(40),
            shutdownTimeout: shutdownTimeout,
            refreshBuffer: refreshBuffer,
            maxPreReadyFailures: 3,
            invalidSessionDelay: { .milliseconds(15) },
            heartbeatJitter: { interval in interval / 2 },
            stableConnection: stableConnection,
            backoffJitter: { $0 }
        )
    }

    static func makeService(
        factory: FakeSocketFactory = FakeSocketFactory(),
        watcher: FakeNetworkWatcher = FakeNetworkWatcher(),
        session: DiscordPresenceService.Session? = sampleSession(),
        config: DiscordPresenceService.Config = fastConfig()
    ) -> (service: DiscordPresenceService, factory: FakeSocketFactory, watcher: FakeNetworkWatcher) {
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: watcher,
            loadSession: { session },
            saveSession: { _ in },
            config: config
        )
        return (service, factory, watcher)
    }

    static func sampleUser() -> DiscordUser {
        DiscordUser(id: "42", username: "lily", globalName: "Lily", avatar: nil)
    }

    static func sampleSession(
        accessToken: String = "access.tok",
        refreshToken: String = "refresh.tok",
        expiresAt: Date = Date.now.addingTimeInterval(604_800),
        user: DiscordUser = sampleUser()
    ) -> DiscordPresenceService.Session {
        DiscordPresenceService.Session(
            accessToken: accessToken, refreshToken: refreshToken, expiresAt: expiresAt, user: user
        )
    }

    static func callbackURL(from request: DiscordOAuthRequest, code: String = "auth.code.1") -> URL? {
        guard let components = URLComponents(url: request.authorizeURL, resolvingAgainstBaseURL: false),
              let state = components.queryItems?.first(where: { $0.name == "state" })?.value
        else { return nil }
        return URL(string: "\(DiscordPresenceService.redirectURI)?code=\(code)&state=\(state)")
    }

    static func sampleTrack(
        id: String = "dQw4w9WgXcQ",
        title: String = "Borderline",
        playing: Bool = true,
        buffering: Bool = false,
        position: Double = 10,
        capturedAt: Date? = nil,
        thumbnail: String? = nil
    ) -> DiscordTrack {
        DiscordTrack(
            id: id, title: title, artists: "Tame Impala", album: "The Slow Rush",
            thumbnail: thumbnail, duration: 240, position: position, speed: 1.0,
            isPlaying: playing, isBuffering: buffering, capturedAt: capturedAt,
            isEpisode: false, isUpload: false, isLocal: false
        )
    }

    static func waitForState(
        _ expected: DiscordConnectionState, on service: DiscordPresenceService, timeout: Duration = .seconds(2)
    ) async -> Bool {
        await waitUntil(timeout: timeout) { await service.state == expected }
    }

    static func waitForFailed(
        on service: DiscordPresenceService, timeout: Duration = .seconds(2)
    ) async -> Bool {
        await waitUntil(timeout: timeout) {
            if case .failed = await service.state { return true }
            return false
        }
    }

    /// For state no fake can signal, with a generous limit so a loaded CI run doesn't flake
    static func waitUntil(timeout: Duration = .seconds(15), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return await condition()
    }

    /// Nothing queued, pending or mid-send, so no further frame can go out without a new event
    static func settled(_ service: DiscordPresenceService) async -> Bool {
        await waitUntil {
            guard await service.sendTask == nil, await service.sendingPresenceSocketID == nil else { return false }
            return await service.pendingSend == false
        }
    }
}

@Suite struct DiscordPresenceServiceTests {
    @Test(.timeLimit(.minutes(1))) func identifiesHeartbeatsAndSendsANewSongWithItsArtworkInOneFrame() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let watcher = DiscordTestHarness.FakeNetworkWatcher()
        let saved = Mutex<DiscordPresenceService.Session?>(nil)
        let lookups = Mutex<[String]>([])
        let releaseLookup = DiscordTestHarness.AsyncQueue<Void>()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: watcher,
            exchangeOAuth: { _, _, _ in
                DiscordTokenResponse(accessToken: "valid.access.value", refreshToken: "valid.refresh.value", expiresIn: 604_800)
            },
            revokeOAuth: { _ in },
            fetchUser: { _ in DiscordTestHarness.sampleUser() },
            lookUpAsset: { url, token in
                lookups.withLock { $0.append("\(token) \(url)") }
                _ = try? await releaseLookup.next()
                return .resolved("mp:external/art")
            },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            config: DiscordTestHarness.fastConfig()
        )

        let request = try await service.beginSignIn()
        let callback = try #require(DiscordTestHarness.callbackURL(from: request))
        let user = try await service.completeSignIn(callbackURL: callback)
        #expect(user.username == "lily")
        #expect(saved.withLock { $0?.accessToken } == "valid.access.value")
        #expect(saved.withLock { $0?.refreshToken } == "valid.refresh.value")

        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let socket = try #require(await factory.nextSocket())

        // Hello triggers minimal Identify + heartbeat loop
        socket.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let identify = try #require(await socket.nextSent(op: 2))
        #expect(identify["d", "token"].string == "Bearer valid.access.value")
        #expect(identify["d", "intents"].int == 0)
        #expect(!identify["d", "presence"].exists)
        #expect(identify["d", "properties", "browser"].string == "Lily")

        // Server-requested heartbeat op 1
        socket.push(#"{"op":1}"#)
        let replyHB = try #require(await socket.nextSent(op: 1))
        #expect(replyHB["op"].int == 1)

        socket.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"sess1","resume_gateway_url":"wss://resume.discord.gg"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))

        let firstPresence = try #require(await socket.nextSent(op: 3))
        #expect(firstPresence["d", "activities"][0]["details"].string == "Borderline")

        // A new song sends nothing while its lookup is pending, however long, leaving the previous frame up
        let art = "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"
        await service.update(
            track: DiscordTestHarness.sampleTrack(id: "aaaaaaaaaaa", title: "With Art", thumbnail: art),
            preferences: DiscordPreferences(enabled: true)
        )
        #expect(await DiscordTestHarness.waitUntil { lookups.withLock { $0 } == ["valid.access.value \(art)"] })
        #expect(await service.awaitingArtwork)
        #expect(await DiscordTestHarness.settled(service))
        #expect(socket.sentOp3Count == 1)
        releaseLookup.push(())
        let withArt = try #require(await socket.nextSent(op: 3))
        #expect(withArt["d", "activities"][0]["details"].string == "With Art")
        #expect(withArt["d", "activities"][0]["assets", "large_image"].string == "mp:external/art")

        // Another song with the same artwork is sent at once with the cached key and no request
        await service.update(
            track: DiscordTestHarness.sampleTrack(id: "bbbbbbbbbbb", title: "Same Album", thumbnail: art),
            preferences: DiscordPreferences(enabled: true)
        )
        let sameAlbum = try #require(await socket.nextSent(op: 3))
        #expect(sameAlbum["d", "activities"][0]["details"].string == "Same Album")
        #expect(sameAlbum["d", "activities"][0]["assets", "large_image"].string == "mp:external/art")
        #expect(lookups.withLock { $0 }.count == 1)
        #expect(await DiscordTestHarness.settled(service))
        #expect(socket.sentOp3Count == 3)

        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func resumesAfterReconnectAndClearsOnInvalidSession() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            revokeOAuth: { _ in },
            fetchUser: { _ in DiscordTestHarness.sampleUser() },
            lookUpAsset: { _, _ in .resolved("mp:external/resume") },
            loadSession: { DiscordTestHarness.sampleSession(accessToken: "tok.abc") },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        await service.update(
            track: DiscordTestHarness.sampleTrack(thumbnail: "https://i.ytimg.com/vi/resume/hqdefault.jpg"),
            preferences: DiscordPreferences(enabled: true)
        )

        // First socket, Identify -> READY -> the song with its image -> op 7 Reconnect
        let s1 = try #require(await factory.nextSocket())
        s1.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await s1.nextSent(op: 2)
        s1.push(#"{"op":0,"s":9,"t":"READY","d":{"session_id":"sess9","resume_gateway_url":"wss://resume.discord.gg"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))
        let shown = try #require(await s1.nextSent(op: 3))
        #expect(shown["d", "activities"][0]["assets", "large_image"].string == "mp:external/resume")
        s1.push(#"{"op":7}"#)

        // Second socket, connects to resume URL, sends op 6 Resume, receives RESUMED + replays presence, then op 9 false
        let s2 = try #require(await factory.nextSocket())
        #expect(factory.urls.last?.absoluteString == "wss://resume.discord.gg/?v=10&encoding=json")
        s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let resume = try #require(await s2.nextSent(op: 6))
        #expect(resume["d", "token"].string == "Bearer tok.abc")
        #expect(resume["d", "session_id"].string == "sess9")
        #expect(resume["d", "seq"].int == 9)
        s2.push(#"{"op":0,"s":10,"t":"RESUMED","d":{}}"#)
        // A frame written to the old socket may have been lost, so the song is replayed, image and all
        let replayed = try #require(await s2.nextSent(op: 3))
        #expect(replayed["d", "activities"][0]["details"].string == "Borderline")
        #expect(replayed["d", "activities"][0]["assets", "large_image"].string == "mp:external/resume")
        s2.push(#"{"op":9,"d":false}"#)

        // Third socket, session cleared, falls back to default gateway and fresh op 2 Identify
        let s3 = try #require(await factory.nextSocket())
        #expect(factory.urls.last?.absoluteString == DiscordGateway.defaultURL?.absoluteString)
        s3.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let freshIdentify = try #require(await s3.nextSent(op: 2))
        #expect(freshIdentify["op"].int == 2)

        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func handlesCloseCodes4004And4008And4010() async throws {
        // 4004 with invalid_grant refresh revokes session, clears storage, emits accessRevoked, never retries
        let saved = Mutex<DiscordPresenceService.Session?>(DiscordTestHarness.sampleSession())
        let factory4004 = DiscordTestHarness.FakeSocketFactory()
        let service4004 = DiscordPresenceService(
            socketFactory: factory4004,
            networkWatcher: DiscordTestHarness.FakeNetworkWatcher(),
            refreshOAuth: { _ in throw DiscordOAuthError.invalidGrant },
            revokeOAuth: { _ in },
            loadSession: { saved.withLock { $0 } },
            saveSession: { session in saved.withLock { $0 = session } },
            config: DiscordTestHarness.fastConfig()
        )
        let revokedTask = Task {
            var iterator = service4004.accessRevoked.makeAsyncIterator()
            return await iterator.next() != nil
        }
        await service4004.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let s4004 = try #require(await factory4004.nextSocket())
        s4004.failWithClose(4004)
        #expect(await revokedTask.value)
        #expect(await DiscordTestHarness.waitForState(.signedOut, on: service4004))
        #expect(saved.withLock { $0 } == nil)
        #expect(factory4004.urls.count == 1)

        // 4008 cools down without being woken by wakeBackoff, then reconnects
        let factory4008 = DiscordTestHarness.FakeSocketFactory()
        let watcher4008 = DiscordTestHarness.FakeNetworkWatcher()
        let service4008 = DiscordPresenceService(
            socketFactory: factory4008,
            networkWatcher: watcher4008,
            revokeOAuth: { _ in },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig(rateLimitCooldown: .milliseconds(160))
        )
        await service4008.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let first4008 = try #require(await factory4008.nextSocket())
        let closedAt = ContinuousClock.now
        first4008.failWithClose(4008)
        try? await Task.sleep(for: .milliseconds(25))
        await service4008.sceneDidChange(active: true)
        watcher4008.triggerAvailable()
        let second4008 = try #require(await factory4008.nextSocket())
        #expect(ContinuousClock.now - closedAt >= .milliseconds(120), "4008 cooldown must not be cut short")
        #expect(factory4008.urls.count == 2)
        second4008.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await second4008.nextSent(op: 2)
        await service4008.clearAndDisconnect()

        // 4010 stops fatally and stops watching the network
        let factory4010 = DiscordTestHarness.FakeSocketFactory()
        let watcher4010 = DiscordTestHarness.FakeNetworkWatcher()
        let service4010 = DiscordPresenceService(
            socketFactory: factory4010,
            networkWatcher: watcher4010,
            revokeOAuth: { _ in },
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        await service4010.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))
        let s4010 = try #require(await factory4010.nextSocket())
        s4010.failWithClose(4010)
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if case .failed = await service4010.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        if case .failed = await service4010.state {
            #expect(factory4010.urls.count == 1)
            #expect(!watcher4010.isRunning)
        } else {
            Issue.record("Expected fatal failed state")
        }
    }

    @Test(.timeLimit(.minutes(1))) func dropsZombieSocketOnMissedAck() async throws {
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
        // READY right behind HELLO, so a slow run can't drop the socket before there's a session to resume
        s1.push(#"{"op":10,"d":{"heartbeat_interval":60}}"#)
        s1.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"z1","resume_gateway_url":"wss://r.discord.gg"}}"#)
        // First heartbeat sent, server never sends op 11 ACK -> next tick closes zombie and reconnects
        _ = await s1.nextSent(op: 1)
        let s2 = try #require(await factory.nextSocket())
        #expect(s1.closedCodes.contains(4000))
        s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        let resume = try #require(await s2.nextSent(op: 6))
        #expect(resume["d", "session_id"].string == "z1")
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func givesUpAfterThreePreReadyFailuresAndRecoversOnRetry() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory(failFirst: 3)
        let watcher = DiscordTestHarness.FakeNetworkWatcher()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: watcher,
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        await service.update(track: DiscordTestHarness.sampleTrack(), preferences: DiscordPreferences(enabled: true))

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if case .failed = await service.state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = await service.state else {
            Issue.record("Expected failed state after 3 pre-READY failures")
            return
        }
        #expect(factory.urls.count == 3)
        #expect(watcher.isRunning, "network watcher stays armed for offline recovery")

        await service.retry()
        let recovered = try #require(await factory.nextSocket())
        recovered.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await recovered.nextSent(op: 2)
        recovered.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"ok"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))
        await service.clearAndDisconnect()
    }

    @Test(.timeLimit(.minutes(1))) func disconnectsWhenIdleAndClearsBeforeShutdown() async throws {
        let factory = DiscordTestHarness.FakeSocketFactory()
        let watcher = DiscordTestHarness.FakeNetworkWatcher()
        let service = DiscordPresenceService(
            socketFactory: factory,
            networkWatcher: watcher,
            loadSession: { DiscordTestHarness.sampleSession() },
            saveSession: { _ in },
            config: DiscordTestHarness.fastConfig()
        )
        await service.update(track: DiscordTestHarness.sampleTrack(playing: true), preferences: DiscordPreferences(enabled: true))
        let s1 = try #require(await factory.nextSocket())
        s1.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await s1.nextSent(op: 2)
        s1.push(#"{"op":0,"s":1,"t":"READY","d":{"session_id":"idle1"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))
        _ = await s1.nextSent(op: 3)

        // Pausing with showWhenPaused off clears activity and disconnects cleanly after idle grace
        await service.update(track: DiscordTestHarness.sampleTrack(playing: false), preferences: DiscordPreferences(enabled: true, showWhenPaused: false))
        let cleared = try #require(await s1.nextSent(op: 3))
        #expect(cleared["d", "activities"].array.isEmpty)
        #expect(await DiscordTestHarness.waitForState(.idle, on: service))
        #expect(!watcher.isRunning)

        // Reconnect and verify clearAndDisconnect sends empty activities before close 1000
        await service.update(track: DiscordTestHarness.sampleTrack(playing: true), preferences: DiscordPreferences(enabled: true))
        let s2 = try #require(await factory.nextSocket())
        s2.push(#"{"op":10,"d":{"heartbeat_interval":5000}}"#)
        _ = await s2.nextSent(op: 2)
        s2.push(#"{"op":0,"s":2,"t":"READY","d":{"session_id":"idle2"}}"#)
        #expect(await DiscordTestHarness.waitForState(.connected, on: service))
        _ = await s2.nextSent(op: 3)

        await service.clearAndDisconnect()
        let shutdownClear = try #require(await s2.nextSent(op: 3))
        #expect(shutdownClear["d", "activities"].array.isEmpty)
        #expect(s2.closedCodes.contains(1000))
        #expect(await service.state == .idle)
    }

    @Test func liveNetworkWatcherNotifiesOnRecoveryAndInterfaceSwitch() {
        #expect(LiveDiscordNetworkWatcher.shouldNotify(for: .init(satisfied: true, recovered: true, interfaceChanged: false)))
        #expect(LiveDiscordNetworkWatcher.shouldNotify(for: .init(satisfied: true, recovered: false, interfaceChanged: true)))
        #expect(!LiveDiscordNetworkWatcher.shouldNotify(for: .init(satisfied: true, recovered: false, interfaceChanged: false)))
        #expect(!LiveDiscordNetworkWatcher.shouldNotify(for: .init(satisfied: false, recovered: false, interfaceChanged: false)))
    }
}
