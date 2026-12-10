import Foundation
import os

extension DiscordPresenceService {
    func applyLatestState() async {
        ensureLoaded()
        guard session != nil else { return }
        applySequence &+= 1
        let seq = applySequence
        let gen = generation
        guard case .activity(let activity) = await buildDesiredActivity(seq: seq, gen: gen) else { return }
        guard applySequence == seq, generation == gen, self.session != nil else { return }
        desiredActivity = activity
        if latestPreferences.status != lastSentStatus || !DiscordActivity.equivalent(activity, lastSentActivity) {
            pendingSend = true
        }
        if !latestPreferences.enabled {
            idleTask?.cancel()
            idleTask = nil
            pauseGraceTask?.cancel()
            pauseGraceTask = nil
            backgroundWaitTask?.cancel()
            backgroundWaitTask = nil
            sendTask?.cancel()
            sendTask = nil
            cancelAssetTask()
            await disconnectForInactive()
            return
        }
        if needsActiveConnection {
            idleTask?.cancel()
            idleTask = nil
            if !gaveUp, gatewayTask == nil {
                startGateway()
            }
            if connectionState == .connected, pendingSend {
                schedulePresenceSend()
            }
        } else if !isSceneActive {
            idleTask?.cancel()
            idleTask = nil
            await disconnectForInactive()
        } else {
            if connectionState == .connected {
                if lastSentActivity != nil {
                    pendingSend = true
                    schedulePresenceSend()
                }
                scheduleIdleDisconnect()
            } else if gatewayTask != nil || connectionState != .idle {
                disconnectGateway()
                setState(.idle)
            }
        }
    }

    func cancelAssetTask() {
        assetTaskID &+= 1
        assetTask?.cancel()
        assetTask = nil
        resolvingAssetURL = nil
        resumeAssetWaiter()
    }

    func resumeAssetWaiter() {
        guard let continuation = assetWaitContinuation else { return }
        assetWaitContinuation = nil
        continuation.resume()
    }

    private func finishAssetWait(taskID: UInt64) {
        guard awaitingAssetTaskID == taskID else { return }
        resumeAssetWaiter()
    }

    /// Waits up to timeout for an in-flight artwork lookup without cancelling it so slow fetches still finish in background
    private func waitForAsset(taskID: UInt64, timeout: Duration) async {
        guard !Task.isCancelled else { return }
        resumeAssetWaiter()
        awaitingAssetTaskID = taskID
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.finishAssetWait(taskID: taskID)
        }
        defer {
            timeoutTask.cancel()
            if awaitingAssetTaskID == taskID { awaitingAssetTaskID = nil }
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || assetTaskID != taskID || resolvingAssetURL == nil {
                    continuation.resume()
                } else {
                    assetWaitContinuation = continuation
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.finishAssetWait(taskID: taskID) }
        }
    }

    private func buildDesiredActivity(seq: UInt64, gen: UInt64) async -> DesiredActivityResult {
        guard latestPreferences.enabled, !pauseGraceExpired, let track = latestTrack,
              DiscordActivity.isEligible(track: track, preferences: latestPreferences)
        else { return .activity(nil) }
        let observedAt = track.capturedAt ?? latestTrackObservedAt ?? now()
        let artworkURL = DiscordActivity.artworkURL(from: track.thumbnail)
        var resolvedAsset: String? = if let artworkURL { await assetCache.cached(for: artworkURL) } else { nil }
        guard applySequence == seq, generation == gen, let accessToken = session?.accessToken,
              latestPreferences.enabled, !pauseGraceExpired, latestTrack == track
        else { return .stale }
        if let artworkURL, resolvedAsset == nil {
            let (_, taskID) = resolveArtworkInBackground(url: artworkURL, accessToken: accessToken)
            if config.assetResolveTimeout > .zero {
                await waitForAsset(taskID: taskID, timeout: config.assetResolveTimeout)
                guard applySequence == seq, generation == gen, session != nil,
                      latestPreferences.enabled, !pauseGraceExpired, latestTrack == track
                else { return .stale }
                resolvedAsset = await assetCache.cached(for: artworkURL)
                guard applySequence == seq, generation == gen, session != nil,
                      latestPreferences.enabled, !pauseGraceExpired, latestTrack == track
                else { return .stale }
            }
        }
        return .activity(
            DiscordActivity.build(for: track, preferences: latestPreferences, largeImage: resolvedAsset, now: observedAt)
        )
    }

    @discardableResult
    private func resolveArtworkInBackground(
        url: String, accessToken: String, allowRetry: Bool = true, force: Bool = false
    ) -> (task: Task<Void, Never>, taskID: UInt64) {
        if !force, resolvingAssetURL == url, let existing = assetTask {
            return (existing, assetTaskID)
        }
        resumeAssetWaiter()
        assetTaskID &+= 1
        let taskID = assetTaskID
        assetTask?.cancel()
        resolvingAssetURL = url
        let attempt = generation
        let task = Task { [weak self] in
            guard let self else { return }
            let result = await self.assetCache.resolve(url: url, accessToken: accessToken)
            await self.handleAssetResult(
                result, url: url, usedToken: accessToken, allowRetry: allowRetry, generation: attempt, taskID: taskID
            )
        }
        assetTask = task
        return (task, taskID)
    }

    private func handleAssetResult(
        _ result: DiscordAPI.AssetLookupResult,
        url: String,
        usedToken: String,
        allowRetry: Bool,
        generation: UInt64,
        taskID: UInt64
    ) async {
        guard !Task.isCancelled, assetTaskID == taskID, generation == self.generation, latestPreferences.enabled else {
            return
        }
        switch result {
        case .resolved:
            if resolvingAssetURL == url { resolvingAssetURL = nil }
            if awaitingAssetTaskID == taskID {
                resumeAssetWaiter()
            } else if DiscordActivity.artworkURL(from: latestTrack?.thumbnail) == url {
                await applyLatestState()
            }
        case .unauthorized:
            guard allowRetry else {
                if resolvingAssetURL == url { resolvingAssetURL = nil }
                finishAssetWait(taskID: taskID)
                return
            }
            // Keep resolvingAssetURL set while refreshing so overlapping updates don't retry with the stale token
            let freshToken = await refreshTokenAfterAsset401(usedToken: usedToken, generation: generation)
            guard !Task.isCancelled, assetTaskID == taskID, generation == self.generation, latestPreferences.enabled else {
                return
            }
            guard let freshToken, DiscordActivity.artworkURL(from: latestTrack?.thumbnail) == url else {
                if resolvingAssetURL == url { resolvingAssetURL = nil }
                finishAssetWait(taskID: taskID)
                return
            }
            resolveArtworkInBackground(url: url, accessToken: freshToken, allowRetry: false, force: true)
        case .rateLimited, .failed:
            if resolvingAssetURL == url { resolvingAssetURL = nil }
            finishAssetWait(taskID: taskID)
        }
    }

    func schedulePresenceSend() {
        guard sendTask == nil else { return }
        if let lastSendAt {
            let elapsed = monotonicNow() - lastSendAt
            if elapsed < config.minSendInterval {
                let wait = config.minSendInterval - elapsed
                sendTask = Task { [weak self] in
                    try? await Task.sleep(for: wait)
                    guard !Task.isCancelled else { return }
                    await self?.sendPresenceNow(force: false)
                }
                return
            }
        }
        sendTask = Task { [weak self] in
            await self?.sendPresenceNow(force: false)
        }
    }

    func sendPresenceNow(force: Bool) async {
        sendTask?.cancel()
        sendTask = nil
        guard connectionState == .connected, let socket = activeSocket, pendingSend else { return }
        let socketID = activeSocketID
        if sendingPresenceSocketID == socketID { return }
        if !force, latestPreferences.status == lastSentStatus, DiscordActivity.equivalent(desiredActivity, lastSentActivity) {
            pendingSend = false
            return
        }
        let gen = generation
        let activity = desiredActivity
        let status = latestPreferences.status
        guard let frame = DiscordGateway.presenceUpdate(status: status, activity: activity, encoder: gatewayEncoder) else { return }
        sendingPresenceSocketID = socketID
        do {
            try await socket.send(frame)
        } catch {
            if sendingPresenceSocketID == socketID { sendingPresenceSocketID = nil }
            guard activeSocketID == socketID, generation == gen else { return }
            Self.log.warning("Discord presence send failed, reconnecting")
            forceReconnect(code: 4000, socketID: socketID)
            return
        }
        if sendingPresenceSocketID == socketID { sendingPresenceSocketID = nil }
        guard activeSocketID == socketID, generation == gen, connectionState == .connected else { return }
        quickResumeFailures = 0
        lastSentActivity = activity
        lastSentStatus = status
        lastSendAt = monotonicNow()
        if DiscordActivity.equivalent(desiredActivity, activity), latestPreferences.status == status {
            pendingSend = false
        } else {
            pendingSend = true
            schedulePresenceSend()
        }
    }
}
