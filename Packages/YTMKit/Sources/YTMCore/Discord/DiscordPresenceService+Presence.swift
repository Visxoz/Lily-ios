import Foundation
import os

extension DiscordPresenceService {
    func applyLatestState() async {
        ensureLoaded()
        guard session != nil else { return }
        (desiredActivity, awaitingArtwork) = buildDesiredActivity()
        if case .send(let frame) = outgoing,
           latestPreferences.status != lastSentStatus || !DiscordActivity.equivalent(frame, lastSentActivity)
        {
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
        lookUpMissingArtwork()
    }

    /// Carries the artwork once its key is cached, until a lookup answers for it the activity is marked as awaiting it
    private func buildDesiredActivity() -> (DiscordActivity?, Bool) {
        guard let track = presentableTrack else { return (nil, false) }
        let artwork = resolvedArtworkURL(for: track.thumbnail).map { assetCache.artwork(for: $0, now: now()) } ?? .textOnly
        let largeImage: String? = if case .key(let key) = artwork { key } else { nil }
        let activity = DiscordActivity.build(
            for: track, preferences: latestPreferences, largeImage: largeImage,
            now: track.capturedAt ?? latestTrackObservedAt ?? now()
        )
        return (activity, artwork == .unknown)
    }

    private var presentableTrack: DiscordTrack? {
        guard latestPreferences.enabled, !pauseGraceExpired, let track = latestTrack,
              DiscordActivity.isEligible(track: track, preferences: latestPreferences)
        else { return nil }
        return track
    }

    private enum Outgoing {
        case send(DiscordActivity?)
        case withhold
    }

    /// A song is never shown without art Discord could proxy, waiting for its lookup and clearing while that cools down
    private var outgoing: Outgoing {
        guard awaitingArtwork, desiredActivity != nil else { return .send(desiredActivity) }
        // After a failure the previous song would be stale, so it is cleared until the retry answers
        return assetCache.cooldownEnd(at: monotonicNow()) == nil ? .withhold : .send(nil)
    }

    /// Lookups run once HELLO proves the socket is reachable, racing READY instead of waiting on it
    private var canLookUpArtwork: Bool {
        activeSocket != nil && heartbeatInterval != nil && !gaveUp && rejectedGatewayToken == nil
    }

    /// Keeps one lookup, or one wait for its cooldown, for the current track's unknown art and cancels any other
    func lookUpMissingArtwork() {
        guard canLookUpArtwork, let url = resolvedArtworkURL(for: presentableTrack?.thumbnail),
              assetCache.artwork(for: url, now: now()) == .unknown
        else { return cancelArtworkLookup() }
        // A retry whose cooldown has ended starts at once rather than waiting on its sleep
        if let lookup = assetLookup, lookup.url == url, lookup.retryAt.map({ monotonicNow() < $0 }) ?? true { return }
        cancelArtworkLookup()
        let id = assetLookupID
        let socketID = activeSocketID
        let lookUp = lookUpAsset
        let start = monotonicNow()
        let retryAt = assetCache.cooldownEnd(at: start)
        let task = Task { [weak self] in
            // One retry per cooldown, honouring Retry-After, so a failing Discord is never asked in a loop
            if let retryAt { try? await Task.sleep(for: retryAt - start) }
            guard let self, await self.beginArtworkLookup(id: id) else { return }
            // The gateway's own token path, so an expiring token is refreshed first rather than earning a 401
            let token: String
            switch await self.ensureFreshAccessToken() {
            case .ready(let current): token = current
            case let outcome: return await self.finishArtworkLookup(Self.assetFailure(outcome), url: url, id: id, socketID: socketID)
            }
            var result = await lookUp(url, token)
            if result == .unauthorised, let outcome = await self.assetTokenReplacing(token, lookupID: id) {
                if case .ready(let fresh) = outcome {
                    result = await lookUp(url, fresh)
                } else {
                    result = Self.assetFailure(outcome)
                }
            }
            await self.finishArtworkLookup(result, url: url, id: id, socketID: socketID)
        }
        assetLookup = (url, task, retryAt)
    }

    /// False for a superseded lookup, otherwise its wait is over so an apply must not restart it
    private func beginArtworkLookup(id: UInt64) -> Bool {
        guard id == assetLookupID, !Task.isCancelled else { return false }
        assetLookup?.retryAt = nil
        return true
    }

    /// A 401's replacement, either the session's newer token or one refresh per session forced by this lookup
    private func assetTokenReplacing(_ rejected: String, lookupID id: UInt64) async -> RefreshOutcome? {
        guard id == assetLookupID, !Task.isCancelled, let current = session else { return nil }
        if current.accessToken != rejected { return .ready(current.accessToken) }
        // Refusing a second refresh is our own cap, so keep the failure transient instead of disabling images
        guard !assetCache.usedRefresh else { return .transientFailure }
        let outcome = await tokenReplacing(rejected)
        // Only a refresh that produced a token spends the claim, so a failed attempt stays transient
        if case .ready = outcome, id == assetLookupID { assetCache.usedRefresh = true }
        return outcome
    }

    /// A token that couldn't be had is transient, keeping a refresh's Retry-After
    private static func assetFailure(_ outcome: RefreshOutcome) -> DiscordAPI.AssetLookup {
        if case .rateLimited(let retryAfter) = outcome { return .rateLimited(retryAfter) }
        return .failed
    }

    func cancelArtworkLookup() {
        assetLookup?.task.cancel()
        assetLookup = nil
        assetLookupID &+= 1
    }

    /// A cancelled or superseded lookup records nothing, any other answer decides the current song's frame
    private func finishArtworkLookup(_ result: DiscordAPI.AssetLookup, url: String, id: UInt64, socketID: UInt64) async {
        guard id == assetLookupID, !Task.isCancelled else { return }
        assetLookup = nil
        if assetCache.record(result, for: url, at: monotonicNow(), wallNow: now(), socketID: socketID) {
            persistAssetCache()
        }
        await applyLatestState()
    }

    /// Drops a transient failure cooldown from an earlier socket on a fresh READY so brief reconnect blips don't stall presence
    func clearAssetFailureCooldown(forSocket socketID: UInt64) {
        let now = monotonicNow()
        guard assetCache.cooldownEnd(at: now) != nil else { return }
        assetCache.clearFailureCooldown(forSocket: socketID)
        if assetCache.cooldownEnd(at: now) == nil, assetLookup?.retryAt != nil {
            cancelArtworkLookup()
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
        guard connectionState == .connected, let socket = activeSocket, pendingSend, case .send(let activity) = outgoing else { return }
        let socketID = activeSocketID
        if sendingPresenceSocketID == socketID { return }
        if !force, latestPreferences.status == lastSentStatus, DiscordActivity.equivalent(activity, lastSentActivity) {
            pendingSend = false
            return
        }
        let gen = generation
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
        switch outgoing {
        case .send(let next) where !DiscordActivity.equivalent(next, activity) || latestPreferences.status != status:
            pendingSend = true
            schedulePresenceSend()
        default:
            pendingSend = false
        }
    }
}
