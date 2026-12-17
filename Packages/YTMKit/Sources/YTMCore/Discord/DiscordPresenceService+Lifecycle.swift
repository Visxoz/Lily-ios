import Foundation
import os

extension DiscordPresenceService {
    var wantsSettingsConnection: Bool {
        settingsVisible && isSceneActive
    }

    var needsActiveConnection: Bool {
        latestPreferences.enabled && (desiredActivity != nil || wantsSettingsConnection)
    }

    var hasActiveGateway: Bool {
        activeSocket != nil || gatewayTask != nil
    }

    /// A give-up that network recovery or a new track may lift
    var canRecoverFromGiveUp: Bool {
        gaveUp && !gaveUpBecauseFatal && session != nil && needsActiveConnection
    }

    var isEligiblePausedTrack: Bool {
        guard let track = latestTrack, latestPreferences.enabled, latestPreferences.showWhenPaused, !track.isPlaying else {
            return false
        }
        return DiscordActivity.isEligible(track: track, preferences: latestPreferences)
    }

    func remainingPauseGrace() -> Duration {
        let limit = isSceneActive ? config.pauseGraceForeground : config.pauseGraceBackground
        let elapsed = pausedSince.map { monotonicNow() - $0 } ?? .zero
        return limit - elapsed
    }

    func updatePauseGraceTimer() {
        pauseGraceTask?.cancel()
        pauseGraceTask = nil
        guard isEligiblePausedTrack else {
            pausedSince = nil
            pauseGraceExpired = false
            return
        }
        if pausedSince == nil {
            pausedSince = monotonicNow()
        }
        guard !pauseGraceExpired else { return }
        let remaining = remainingPauseGrace()
        if remaining <= .zero {
            pauseGraceExpired = true
            pauseGraceTask = Task { [weak self] in await self?.applyLatestState() }
            return
        }
        let tolerance = min(remaining * 0.05, .seconds(5))
        pauseGraceTask = Task { [weak self] in
            try? await Task.sleep(for: remaining, tolerance: tolerance)
            guard !Task.isCancelled else { return }
            await self?.expirePauseGrace()
        }
    }

    private func expirePauseGrace() async {
        pauseGraceTask = nil
        pauseGraceExpired = true
        await applyLatestState()
    }

    func waitForBackgroundPauseFlush(maxWait: Duration? = nil) async {
        updatePauseGraceTimer()
        let isActiveSession = hasActiveGateway || connectionState == .connected || connectionState == .connecting
        guard session != nil, isActiveSession, latestTrack?.isPlaying != true else { return }
        let grace = remainingPauseGrace()
        let waitDuration = maxWait.map { min(grace, max(.zero, $0)) } ?? grace
        let shouldFlushNow = !latestPreferences.enabled || !latestPreferences.showWhenPaused
            || pauseGraceExpired || !isEligiblePausedTrack || waitDuration <= .zero
        if shouldFlushNow {
            if waitDuration <= .zero, isEligiblePausedTrack { pauseGraceExpired = true }
            debounceTask?.cancel()
            debounceTask = nil
            pauseGraceTask?.cancel()
            pauseGraceTask = nil
            await flushDisconnectNow()
            return
        }
        // Background wait owns expiry here so a duplicate grace timer can't race it
        pauseGraceTask?.cancel()
        pauseGraceTask = nil
        backgroundWaitTask?.cancel()
        let waitTask = Task<Void, Never> {
            try? await Task.sleep(for: waitDuration)
        }
        backgroundWaitTask = waitTask
        await withTaskCancellationHandler {
            await waitTask.value
        } onCancel: {
            waitTask.cancel()
        }
        if backgroundWaitTask == waitTask {
            backgroundWaitTask = nil
        }
        guard !Task.isCancelled, !waitTask.isCancelled, !isSceneActive, session != nil, latestTrack?.isPlaying != true else {
            return
        }
        pauseGraceExpired = true
        debounceTask?.cancel()
        debounceTask = nil
        await flushDisconnectNow()
    }

    func scheduleIdleDisconnect() {
        guard idleTask == nil else { return }
        let delay = config.idleDisconnectDelay
        let tolerance = min(delay * 0.1, .seconds(2))
        idleTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay, tolerance: tolerance) }
            guard !Task.isCancelled else { return }
            await self?.disconnectIfIdle()
        }
    }

    private func disconnectIfIdle() async {
        idleTask = nil
        guard !needsActiveConnection else { return }
        await flushDisconnectNow()
    }

    func disconnectForInactive() async {
        if hasActiveGateway || connectionState == .connected || connectionState == .connecting {
            await flushDisconnectNow()
        } else if connectionState != .idle {
            disconnectGateway()
            setState(.idle)
        }
    }

    func flushDisconnectNow() async {
        let myGen = generation
        await disconnectClearingPresence()
        guard generation == myGen, session != nil else { return }
        if needsActiveConnection, !gaveUp, gatewayTask == nil {
            startGateway()
        }
    }

    /// Drops the gateway and queued presence, clearing what Discord shows before the socket closes
    func disconnectClearingPresence() async {
        let detached = detachActiveSocketForClear()
        disconnectGateway()
        clearDesiredPresence()
        if session != nil { setState(.idle) }
        if let detached { await sendClearAndClose(detached) }
    }

    func clearDesiredPresence() {
        desiredActivity = nil
        awaitingArtwork = false
        pendingSend = false
        sendingPresenceSocketID = nil
    }

    /// Detach before any teardown, which forgets what was last sent
    func detachActiveSocketForClear() -> DetachedSocket? {
        guard let socket = activeSocket else { return nil }
        let detached = DetachedSocket(
            socket: socket,
            needsClear: connectionState == .connected && lastSentActivity != nil,
            status: latestPreferences.status
        )
        activeSocket = nil
        activeSocketID &+= 1
        return detached
    }

    func sendClearAndClose(_ detached: DetachedSocket) async {
        let socket = detached.socket
        if detached.needsClear,
           let frame = DiscordGateway.presenceUpdate(status: detached.status, activity: nil, encoder: gatewayEncoder)
        {
            let timeout = config.shutdownTimeout
            let guardTask = Task {
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                socket.close(code: 1000)
            }
            try? await socket.send(frame)
            guardTask.cancel()
        }
        socket.close(code: 1000)
    }

    func disconnectGateway() {
        resetFailuresIfStable()
        cancelArtworkLookup()
        gatewayRunID &+= 1
        forcedReconnectCode = nil
        timedOutSocketID = nil
        sendingPresenceSocketID = nil
        quickResumeFailures = 0
        // Normal closure invalidates the gateway session, so the next connect starts with Identify
        resumeState = nil
        lastSequence = nil
        lastSentActivity = nil
        lastSentStatus = nil
        heartbeatInterval = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        backoffSleepTask?.cancel()
        backoffSleepTask = nil
        rateLimitSleepTask?.cancel()
        rateLimitSleepTask = nil
        gatewayTask?.cancel()
        gatewayTask = nil
        activeSocket?.close(code: 1000)
        activeSocket = nil
        activeSocketID &+= 1
        stopNetworkWatcher()
    }

    func resetGatewayState() {
        resumeState = nil
        lastSequence = nil
        heartbeatInterval = nil
        awaitingAck = false
        resetFailureState()
        quickResumeFailures = 0
        rateLimitedUntil = nil
        pausedSince = nil
        pauseGraceExpired = false
        rejectedGatewayToken = nil
        replacementGatewayToken = nil
        // Keys and a refusal belong to the account that asked, so a new sign-in starts afresh
        cancelArtworkLookup()
        assetCache = DiscordAssetCache()
        assetCacheLoaded = false
        removePersistedAssetCache()
    }

    func resetFailureState() {
        preReadyFailures = 0
        backoffAttempt = 0
        gaveUp = false
        gaveUpBecauseFatal = false
    }

    /// Ends the session's READY window, and only a session up for stableConnection clears the failure counters
    @discardableResult
    func resetFailuresIfStable() -> Bool {
        guard let readyAt else { return false }
        self.readyAt = nil
        guard monotonicNow() - readyAt >= config.stableConnection else { return false }
        resetFailureState()
        replacementGatewayToken = nil
        return true
    }

    func clearResumeState() {
        resumeState = nil
        lastSequence = nil
    }

    func cancelAuxTasks() {
        debounceTask?.cancel()
        debounceTask = nil
        sendTask?.cancel()
        sendTask = nil
        pauseGraceTask?.cancel()
        pauseGraceTask = nil
        idleTask?.cancel()
        idleTask = nil
        settingsTask?.cancel()
        settingsTask = nil
        retryTask?.cancel()
        retryTask = nil
        backgroundWaitTask?.cancel()
        backgroundWaitTask = nil
    }

    func cancelAllTasks() {
        cancelAuxTasks()
        disconnectGateway()
    }

    /// Runs NWPathMonitor only while recovering or waiting offline so healthy sessions avoid path wakeups
    func ensureNetworkWatcherRunning() {
        guard !isWatchingNetwork else { return }
        isWatchingNetwork = true
        networkWatcher.start { [weak self] in
            Task { [weak self] in await self?.handleNetworkAvailable() }
        }
    }

    func stopNetworkWatcher() {
        guard isWatchingNetwork else { return }
        isWatchingNetwork = false
        networkWatcher.stop()
    }

    private func handleNetworkAvailable() {
        if canRecoverFromGiveUp {
            resetFailureState()
            clearResumeState()
            if gatewayTask == nil { startGateway() }
            return
        }
        wakeBackoff()
    }
}
