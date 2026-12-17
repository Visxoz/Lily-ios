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
        /// A session must stay up this long after READY before its failure counters reset
        var stableConnection: Duration = .seconds(60)
        var backoffJitter: @Sendable (Duration) -> Duration = { wait in wait * Double.random(in: 0.5...1) }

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
        let needsClear: Bool
        let status: DiscordStatus
    }

    public static let shared = DiscordPresenceService(assetCacheURL: defaultAssetCacheURL, writesSessionHint: true)
    static let applicationID = "1580443928241504298"
    static let callbackScheme = "lily-auth"
    static let redirectURI = "lily-auth://discord/callback"

    static let log = Logger(subsystem: "Lily", category: "Discord")
    private static let keychainKey = "discord.session"
    private static let sessionHintKey = "lily.discord.hasSession"
    private static let defaultAssetCacheURL = URL.cachesDirectory
        .appending(path: "Lily", directoryHint: .isDirectory)
        .appending(path: "discord-assets.json", directoryHint: .notDirectory)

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
    let lookUpAsset: @Sendable (String, String) async -> DiscordAPI.AssetLookup
    private enum SessionLoad {
        case loaded(Session?)
        case unavailable
    }

    private let loadSessionState: @Sendable () -> SessionLoad
    private let saveSession: @Sendable (Session?) -> Void
    let assetCacheURL: URL?
    private let writesSessionHint: Bool
    let now: @Sendable () -> Date
    let monotonicNow: @Sendable () -> ContinuousClock.Instant
    let config: Config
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

    var latestTrack: DiscordTrack?
    var latestTrackObservedAt: Date?
    var latestPreferences = DiscordPreferences(enabled: false)
    private var lastTrackID: String?
    var settingsVisible = false
    var isSceneActive = true
    var pausedSince: ContinuousClock.Instant?
    var pauseGraceExpired = false

    var assetCache = DiscordAssetCache()
    var assetCacheLoaded = false
    var assetCacheSaveTask: Task<Void, Never>?
    /// Cached validated artwork URL for the last thumbnail so pause, seek and settings changes skip URL parsing
    private var cachedArtworkSource: String?
    private var cachedArtworkURL: String?
    /// Only the current track's artwork matters, so one lookup, or its wait for a cooldown, runs at a time
    var assetLookup: (url: String, task: Task<Void, Never>, retryAt: ContinuousClock.Instant?)?
    var assetLookupID: UInt64 = 0

    var desiredActivity: DiscordActivity?
    /// The desired activity's art has no known key yet, so it may not be sent
    var awaitingArtwork = false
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
    var readyAt: ContinuousClock.Instant?
    var rejectedGatewayToken: String?
    var replacementGatewayToken: String?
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
    var settingsTask: Task<Void, Never>?
    var retryTask: Task<Void, Never>?
    var backgroundWaitTask: Task<Void, Never>?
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
        lookUpAsset: @escaping @Sendable (String, String) async -> DiscordAPI.AssetLookup = { url, accessToken in
            await DiscordAPI.lookUpExternalAsset(url: url, accessToken: accessToken)
        },
        loadSession: (@Sendable () -> Session?)? = nil,
        saveSession: @escaping @Sendable (Session?) -> Void = { session in
            Keychain.set(session.flatMap { try? JSONEncoder().encode($0) }, for: DiscordPresenceService.keychainKey)
        },
        now: @escaping @Sendable () -> Date = { .now },
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        config: Config = .live,
        assetCacheURL: URL? = nil,
        writesSessionHint: Bool = false
    ) {
        self.socketFactory = socketFactory
        self.networkWatcher = networkWatcher
        self.exchangeOAuth = exchangeOAuth
        self.refreshOAuth = refreshOAuth
        self.revokeOAuth = revokeOAuth
        self.fetchUser = fetchUser
        self.lookUpAsset = lookUpAsset
        if let loadSession {
            loadSessionState = { .loaded(loadSession()) }
        } else {
            loadSessionState = {
                switch Keychain.read(for: DiscordPresenceService.keychainKey) {
                case .data(let data): .loaded(try? JSONDecoder().decode(Session.self, from: data))
                case .missing: .loaded(nil)
                case .unavailable: .unavailable
                }
            }
        }
        self.saveSession = saveSession
        self.assetCacheURL = assetCacheURL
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
        settingsTask?.cancel()
        retryTask?.cancel()
        backgroundWaitTask?.cancel()
        refreshTask?.cancel()
        assetLookup?.task.cancel()
        assetCacheSaveTask?.cancel()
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
        // Lookups start when the debounce applies, so rapid skips cost one request, but older art stops at once
        if let lookup = assetLookup, lookup.url != resolvedArtworkURL(for: track?.thumbnail) {
            cancelArtworkLookup()
        }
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

    public func sceneDidChange(active: Bool, maxPauseWait: Duration? = nil) async {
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
            if canRecoverFromGiveUp {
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
        await waitForBackgroundPauseFlush(maxWait: maxPauseWait)
    }

    public func retry() {
        ensureLoaded()
        guard session != nil else { return }
        resetFailureState()
        quickResumeFailures = 0
        if connectionState == .connected {
            debounceTask?.cancel()
            debounceTask = nil
            // Forgetting the sent status makes the refresh resend through the send interval, so taps coalesce
            lastSentStatus = nil
        } else {
            clearResumeState()
            if gatewayTask != nil {
                wakeBackoff()
                return
            }
            guard latestPreferences.enabled && (latestTrack != nil || wantsSettingsConnection) else {
                disconnectGateway()
                setState(.idle)
                return
            }
        }
        retryTask?.cancel()
        retryTask = Task { [weak self] in await self?.applyLatestState() }
    }

    public func clearAndDisconnect() async {
        ensureLoaded()
        cancelAuxTasks()
        await disconnectClearingPresence()
    }

    func resolvedArtworkURL(for thumbnail: String?) -> String? {
        if thumbnail == cachedArtworkSource { return cachedArtworkURL }
        let resolved = DiscordActivity.artworkURL(from: thumbnail)
        cachedArtworkSource = thumbnail
        cachedArtworkURL = resolved
        return resolved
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
        switch loadSessionState() {
        case .loaded(let found):
            loadedSession = true
            session = found
            updateSessionHint(found != nil)
            if let found {
                loadPersistedAssetsIfNeeded(for: found.user.id)
                if connectionState == .signedOut {
                    setState(.idle)
                }
            }
        case .unavailable:
            // Leave loadedSession false and keep the hint intact so an unlocked retry finds the session
            break
        }
    }

    func loadPersistedAssetsIfNeeded(for accountID: String) {
        guard !assetCacheLoaded, let url = assetCacheURL else { return }
        assetCacheLoaded = true
        guard let data = try? Data(contentsOf: url),
              let persisted = try? JSONDecoder().decode(DiscordAssetCache.Persisted.self, from: data)
        else { return }
        assetCache.load(persisted, for: accountID, now: now())
    }

    func persistAssetCache() {
        guard let url = assetCacheURL, let accountID = session?.user.id else { return }
        let snapshot = assetCache.persisted(for: accountID, now: now())
        let previous = assetCacheSaveTask
        previous?.cancel()
        assetCacheSaveTask = Task.detached(priority: .utility) {
            await previous?.value
            guard !Task.isCancelled, let data = try? JSONEncoder().encode(snapshot) else { return }
            url.save(data, log: DiscordPresenceService.log)
        }
    }

    func removePersistedAssetCache() {
        let previous = assetCacheSaveTask
        previous?.cancel()
        guard let url = assetCacheURL else {
            assetCacheSaveTask = nil
            return
        }
        assetCacheSaveTask = Task.detached(priority: .utility) {
            await previous?.value
            try? FileManager.default.removeItem(at: url)
        }
    }

    func setState(_ next: DiscordConnectionState) {
        guard connectionState != next else { return }
        connectionState = next
        stateContinuation.yield(next)
    }
}
