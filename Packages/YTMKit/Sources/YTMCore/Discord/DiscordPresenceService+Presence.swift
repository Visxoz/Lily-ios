import Foundation
import os

extension DiscordPresenceService {
    func applyLatestState() async {
        ensureLoaded()
        guard session != nil else { return }
        let activity = buildDesiredActivity()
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

    private func buildDesiredActivity() -> DiscordActivity? {
        guard latestPreferences.enabled, !pauseGraceExpired, let track = latestTrack else { return nil }
        return DiscordActivity.build(
            for: track, preferences: latestPreferences, now: track.capturedAt ?? latestTrackObservedAt ?? now()
        )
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
