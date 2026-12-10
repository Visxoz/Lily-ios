import Foundation
import os

/// Maintains a battery-aware Discord Gateway v10 session and publishes Rich Presence on demand
public actor DiscordPresenceService {
    struct Session: Codable, Equatable, Sendable {
        static let defaultLifetime: TimeInterval = 604_800
        let accessToken: String
        let refreshToken: String
        let expiresAt: Date
        let user: DiscordUser
        var lifetime: TimeInterval?
    }

    enum RefreshOutcome: Equatable, Sendable {
        case ready(String)
        case revoked
        case rateLimited(Duration)
        case transientFailure
    }

    struct Config: Sendable {
        var debounce: Duration = .seconds(1)
        var assetResolveTimeout: Duration = .milliseconds(750)
        var minSendInterval: Duration = .seconds(5)
        var pauseGraceForeground: Duration = .seconds(10 * 60)
        var pauseGraceBackground: Duration = .seconds(15)
        var idleDisconnectDelay: Duration = .seconds(30)
        var handshakeTimeout: Duration = .seconds(15)
        var ackGrace: Duration = DiscordGateway.ackGrace
        var rateLimitCooldown: Duration = DiscordGateway.rateLimitCooldown
        var minBackoff: Duration = DiscordGateway.minBackoff
        var maxBackoff: Duration = DiscordGateway.maxBackoff
        var shutdownTimeout: Duration = .milliseconds(1500)
        var refreshBuffer: Duration = .seconds(3600)
        var maxPreReadyFailures = DiscordGateway.maxPreReadyFailures
        var invalidSessionDelay: @Sendable () -> Duration = { .milliseconds(Int.random(in: 1000...3000)) }
        var heartbeatJitter: @Sendable (Duration) -> Duration = { interval in
            interval * Double.random(in: 0.1...0.9)
        }

        static let live = Config()
    }

    enum SessionOutcome {
        case reconnectImmediately
        case invalidSession(resumable: Bool)
        case closed(Int)
        case failed
        case cancelled
    }

    struct DetachedSocket: Sendable {
        let socket: any DiscordSocket
        let wasConnected: Bool
        let status: DiscordStatus
    }

    enum DesiredActivityResult {
        case activity(DiscordActivity?)
        case stale
    }

    public static let shared = DiscordPresenceService(writesSessionHint: true)
    static let applicationID = "1580443928241504298"
    static let callbackScheme = "lily-auth"
    static let redirectURI = "lily-auth://discord/callback"

    static let log = Logger(subsystem: "Lily", category: "Discord")
    private static let keychainKey = "discord.session"
    private static let sessionHintKey = "lily.discord.hasSession"

    /// Cheap UserDefaults mirror of whether Keychain holds a session so cold launch skips Mach IPC when signed out
    public nonisolated static var hasStoredSessionHint: Bool {
        UserDefaults.standard.object(forKey: sessionHintKey) == nil
            || UserDefaults.standard.bool(forKey: sessionHintKey)
    }

    public nonisolated let stateUpdates: AsyncStream<DiscordConnectionState>
    public nonisolated let accessRevoked: AsyncStream<Void>

    private let stateContinuation: AsyncStream<DiscordConnectionState>.Continuation
    let revokedContinuation: AsyncStream<Void>.Continuation
    let socketFactory: any DiscordSocketFactory
    let networkWatcher: any DiscordNetworkWatching
    let exchangeOAuth: @Sendable (String, String, String) async throws -> DiscordTokenResponse
    let refreshOAuth: @Sendable (String) async throws -> DiscordTokenResponse
    let revokeOAuth: @Sendable (String) async -> Void
    let fetchUser: @Sendable (String) async throws -> DiscordUser
    private let loadSession: @Sendable () -> Session?
    private let saveSession: @Sendable (Session?) -> Void
    private let writesSessionHint: Bool
    let now: @Sendable () -> Date
    let monotonicNow: @Sendable () -> ContinuousClock.Instant
    let config: Config
    let assetCache: DiscordAssetCache
    let gatewayEncoder = JSONEncoder()
    let gatewayDecoder = JSONDecoder()

    var loadedSession = false
    var session: Session?
    var sessionOriginState: String?
    var tokenRefreshBackoffUntil: ContinuousClock.Instant?
    var pendingChallenge: DiscordOAuthChallenge?
    var connectionState: DiscordConnectionState = .signedOut
    var generation: UInt64 = 0
    var signInAttempt: UInt64 = 0
    var applySequence: UInt64 = 0

    var latestTrack: DiscordTrack?
    var latestTrackObservedAt: Date?
    var latestPreferences = DiscordPreferences(enabled: false)
    private var lastTrackID: String?
    var settingsVisible = false
    var isSceneActive = true
    var pausedSince: ContinuousClock.Instant?
    var pauseGraceExpired = false

    var desiredActivity: DiscordActivity?
    var lastSentActivity: DiscordActivity?
    var lastSentStatus: DiscordStatus?
    var lastSendAt: ContinuousClock.Instant?
    var pendingSend = false
    var sendingPresenceSocketID: UInt64?

    var activeSocket: (any DiscordSocket)?
    var activeSocketID: UInt64 = 0
    var gatewayRunID: UInt64 = 0
    var forcedReconnectCode: Int?
    var timedOutSocketID: UInt64?
    var resumeState: DiscordResumeState?
    var lastSequence: Int?
    var heartbeatInterval: Duration?
    var awaitingAck = false
    var lastAckAt: ContinuousClock.Instant = .now
    var receivedReadyThisAttempt = false
    var preReadyFailures = 0
    var backoffAttempt = 0
    var quickResumeFailures = 0
    var gaveUp = false
    var gaveUpBecauseFatal = false
    var rateLimitedUntil: ContinuousClock.Instant?
    var isWatchingNetwork = false

    var gatewayTask: Task<Void, Never>?
    var heartbeatTask: Task<Void, Never>?
    var backoffSleepTask: Task<Void, Never>?
    var rateLimitSleepTask: Task<Void, Never>?
    var debounceTask: Task<Void, Never>?
    var sendTask: Task<Void, Never>?
    var pauseGraceTask: Task<Void, Never>?
    var idleTask: Task<Void, Never>?
    var assetTask: Task<Void, Never>?
    var assetTaskID: UInt64 = 0
    var resolvingAssetURL: String?
    var awaitingAssetTaskID: UInt64?
    var assetWaitContinuation: CheckedContinuation<Void, Never>?
    var settingsTask: Task<Void, Never>?
    var retryTask: Task<Void, Never>?
    var backgroundWaitTask: Task<Void, Never>?
    var cacheClearTask: Task<Void, Never>?
    var refreshTask: Task<RefreshOutcome, Never>?
    var refreshTaskID: UInt64 = 0
    var refreshTaskGeneration: UInt64 = 0

    init(
        socketFactory: any DiscordSocketFactory = LiveDiscordSocketFactory(),
        networkWatcher: any DiscordNetworkWatching = LiveDiscordNetworkWatcher(),
        exchangeOAuth: @escaping @Sendable (String, String, String) async throws -> DiscordTokenResponse = { code, verifier, redirectURI in
            try await DiscordOAuth.exchange(code: code, verifier: verifier, redirectURI: redirectURI)
        },
        refreshOAuth: @escaping @Sendable (String) async throws -> DiscordTokenResponse = { refreshToken in
            try await DiscordOAuth.refresh(refreshToken: refreshToken)
        },
        revokeOAuth: @escaping @Sendable (String) async -> Void = { refreshToken in
            await DiscordOAuth.revoke(token: refreshToken)
        },
        fetchUser: @escaping @Sendable (String) async throws -> DiscordUser = { accessToken in
            try await DiscordAPI.fetchCurrentUser(accessToken: accessToken)
        },
        assetCache: DiscordAssetCache = DiscordAssetCache(),
        loadSession: @escaping @Sendable () -> Session? = {
            Keychain.data(for: DiscordPresenceService.keychainKey).flatMap { try? JSONDecoder().decode(Session.self, from: $0) }
        },
        saveSession: @escaping @Sendable (Session?) -> Void = { session in
            Keychain.set(session.flatMap { try? JSONEncoder().encode($0) }, for: DiscordPresenceService.keychainKey)
        },
        now: @escaping @Sendable () -> Date = { .now },
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        config: Config = .live,
        writesSessionHint: Bool = false
    ) {
        self.socketFactory = socketFactory
        self.networkWatcher = networkWatcher
        self.exchangeOAuth = exchangeOAuth
        self.refreshOAuth = refreshOAuth
        self.revokeOAuth = revokeOAuth
        self.fetchUser = fetchUser
        self.assetCache = assetCache
        self.loadSession = loadSession
        self.saveSession = saveSession
        self.writesSessionHint = writesSessionHint
        self.now = now
        self.monotonicNow = monotonicNow
        self.config = config
        (stateUpdates, stateContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
        (accessRevoked, revokedContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    deinit {
        gatewayTask?.cancel()
        heartbeatTask?.cancel()
        backoffSleepTask?.cancel()
        rateLimitSleepTask?.cancel()
        debounceTask?.cancel()
        sendTask?.cancel()
        pauseGraceTask?.cancel()
        idleTask?.cancel()
        assetTask?.cancel()
        settingsTask?.cancel()
        retryTask?.cancel()
        backgroundWaitTask?.cancel()
        cacheClearTask?.cancel()
        refreshTask?.cancel()
        activeSocket?.close(code: 1000)
        networkWatcher.stop()
        stateContinuation.finish()
        revokedContinuation.finish()
    }

    public var user: DiscordUser? {
        ensureLoaded()
        return session?.user
    }

    public var state: DiscordConnectionState {
        ensureLoaded()
        return connectionState
    }

    public func update(track: DiscordTrack?, preferences: DiscordPreferences) {
        ensureLoaded()
        let enabledToggled = latestPreferences.enabled != preferences.enabled
        let enabledTurnedOn = !latestPreferences.enabled && preferences.enabled
        latestTrack = track
        latestTrackObservedAt = track?.capturedAt ?? (track != nil ? now() : nil)
        latestPreferences = preferences
        applySequence &+= 1
        resumeAssetWaiter()
        if track?.id != lastTrackID {
            lastTrackID = track?.id
            if gaveUp, !gaveUpBecauseFatal {
                resetFailureState()
            }
        }
        if enabledTurnedOn {
            resetFailureState()
        }
        if track?.isPlaying == true || !preferences.enabled || !preferences.showWhenPaused {
            backgroundWaitTask?.cancel()
            backgroundWaitTask = nil
        }
        debounceTask?.cancel()
        debounceTask = nil
        if session == nil || (!preferences.enabled && !enabledToggled && !hasActiveGateway && connectionState == .idle) {
            return
        }
        updatePauseGraceTimer()
        if enabledToggled {
            debounceTask = Task { [weak self] in await self?.applyLatestState() }
        } else {
            let delay = config.debounce
            debounceTask = Task { [weak self] in
                if delay > .zero { try? await Task.sleep(for: delay) }
                guard !Task.isCancelled else { return }
                await self?.applyLatestState()
            }
        }
    }

    public func setSettingsVisible(_ visible: Bool) {
        ensureLoaded()
        guard settingsVisible != visible else { return }
        settingsVisible = visible
        settingsTask?.cancel()
        settingsTask = Task { [weak self] in await self?.applyLatestState() }
    }

    public func sceneDidChange(active: Bool) async {
        // Drop cancelled background handoffs so an older task can't flip isSceneActive after foregrounding
        guard active || !Task.isCancelled else { return }
        ensureLoaded()
        isSceneActive = active
        if active {
            backgroundWaitTask?.cancel()
            backgroundWaitTask = nil
            if connectionState == .connected, let interval = heartbeatInterval,
               monotonicNow() - lastAckAt > interval + config.ackGrace
            {
                Self.log.info("Discord heartbeat went stale while suspended, reconnecting")
                forceReconnect(code: 4000)
            } else {
                wakeBackoff()
            }
            updatePauseGraceTimer()
            if gaveUp, !gaveUpBecauseFatal, session != nil, needsActiveConnection {
                ensureNetworkWatcherRunning()
            }
            if session != nil, wantsSettingsConnection || (latestPreferences.enabled && latestTrack != nil && gatewayTask == nil && !gaveUp) {
                await applyLatestState()
            }
            return
        }
        if !needsActiveConnection || gaveUp {
            stopNetworkWatcher()
        }
        await waitForBackgroundPauseFlush()
    }

    public func retry() {
        ensureLoaded()
        guard session != nil else { return }
        resetFailureState()
        quickResumeFailures = 0
        if connectionState == .connected {
            debounceTask?.cancel()
            debounceTask = nil
            lastSentActivity = nil
            pendingSend = true
            retryTask?.cancel()
            retryTask = Task { [weak self] in
                guard let self else { return }
                await self.applyLatestState()
                guard !Task.isCancelled else { return }
                await self.sendPresenceNow(force: true)
            }
        } else {
            clearResumeState()
            if gatewayTask != nil {
                wakeBackoff()
            } else if latestPreferences.enabled && (latestTrack != nil || wantsSettingsConnection) {
                retryTask?.cancel()
                retryTask = Task { [weak self] in await self?.applyLatestState() }
            } else {
                disconnectGateway()
                setState(.idle)
            }
        }
    }

    public func clearAndDisconnect() async {
        ensureLoaded()
        let shouldClear = lastSentActivity != nil
        let detached = detachActiveSocketForClear()
        cancelAllTasks()
        desiredActivity = nil
        pendingSend = false
        sendingPresenceSocketID = nil
        if session != nil { setState(.idle) }
        if let detached {
            await sendClearAndClose(
                socket: detached.socket, wasConnected: detached.wasConnected && shouldClear, status: detached.status
            )
        }
    }

    func persistSession(_ next: Session?) {
        saveSession(next)
        updateSessionHint(next != nil)
    }

    private func updateSessionHint(_ hasSession: Bool) {
        guard writesSessionHint else { return }
        UserDefaults.standard.set(hasSession, forKey: Self.sessionHintKey)
    }

    func ensureLoaded() {
        guard !loadedSession else { return }
        loadedSession = true
        session = loadSession()
        updateSessionHint(session != nil)
        if session != nil, connectionState == .signedOut {
            setState(.idle)
        }
    }

    func setState(_ next: DiscordConnectionState) {
        guard connectionState != next else { return }
        connectionState = next
        stateContinuation.yield(next)
    }
}
