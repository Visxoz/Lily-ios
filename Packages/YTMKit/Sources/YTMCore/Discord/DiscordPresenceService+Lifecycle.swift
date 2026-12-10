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

    func waitForBackgroundPauseFlush() async {
        updatePauseGraceTimer()
        let isActiveSession = hasActiveGateway || connectionState == .connected || connectionState == .connecting
        guard session != nil, isActiveSession, latestTrack?.isPlaying != true else { return }
        let waitDuration = remainingPauseGrace()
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
        let shouldClear = lastSentActivity != nil
        let detached = detachActiveSocketForClear()
        disconnectGateway()
        desiredActivity = nil
        pendingSend = false
        sendingPresenceSocketID = nil
        if session != nil { setState(.idle) }
        if let detached {
            await sendClearAndClose(
                socket: detached.socket,
                wasConnected: detached.wasConnected && shouldClear,
                status: detached.status
            )
        }
        guard generation == myGen, session != nil else { return }
        if needsActiveConnection, !gaveUp, gatewayTask == nil {
            startGateway()
        }
    }

    func detachActiveSocketForClear() -> DetachedSocket? {
        guard let socket = activeSocket else { return nil }
        let detached = DetachedSocket(
            socket: socket,
            wasConnected: connectionState == .connected,
            status: latestPreferences.status
        )
        activeSocket = nil
        activeSocketID &+= 1
        return detached
    }

    func sendClearAndClose(socket: any DiscordSocket, wasConnected: Bool, status: DiscordStatus) async {
        if wasConnected,
           let frame = DiscordGateway.presenceUpdate(status: status, activity: nil, encoder: gatewayEncoder)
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
    }

    func resetFailureState() {
        preReadyFailures = 0
        backoffAttempt = 0
        gaveUp = false
        gaveUpBecauseFatal = false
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
        cancelAssetTask()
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
        if gaveUp, !gaveUpBecauseFatal, session != nil, needsActiveConnection {
            resetFailureState()
            clearResumeState()
            if gatewayTask == nil { startGateway() }
            return
        }
        wakeBackoff()
    }
}
