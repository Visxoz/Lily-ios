import Foundation
import Observation
import SwiftUI
import UIKit
import YTMCore
import YTMPlayback

private nonisolated struct DiscordSnapshot: Equatable, Sendable {
    let track: Track?
    let presentations: Int
    let isPlaying: Bool
    let isBuffering: Bool
    let duration: Double
    let lastSeek: Seek
    let speed: Double
    let isLocal: Bool
    let preferences: DiscordPreferences
}

extension AppModel {
    private var hasActiveDiscordConnection: Bool { discordState == .connected || discordState == .connecting }

    /// Starts Discord Rich Presence off the launch path, reacting to player and settings changes without polling
    func startDiscord() async {
        // Avoid touching the service or Keychain at launch when Discord has never been connected
        if DiscordPresenceService.hasStoredSessionHint {
            let generation = discordAuthGeneration
            if let user = await DiscordPresenceService.shared.user {
                let state = await DiscordPresenceService.shared.state
                if discordAuthGeneration == generation {
                    discordUser = user
                    discordState = state
                    ensureDiscordListeners()
                    if discordSettingsVisible {
                        enqueueDiscord { await DiscordPresenceService.shared.setSettingsVisible(true) }
                    }
                    if discordInBackground { enterDiscordBackground() }
                }
            }
        }
        let changes = Observations { () -> DiscordSnapshot? in
            // Short-circuit before reading player state so unused or disabled Discord has zero observation cost
            guard self.discordUser != nil, self.discordPreferences.enabled else { return nil }
            let player = self.player
            guard !player.isPlayingStorySoundtrack else { return nil }
            let track = player.current
            return DiscordSnapshot(
                track: track,
                presentations: player.presentations,
                isPlaying: player.isPlaying,
                isBuffering: player.isBuffering,
                duration: player.duration,
                lastSeek: player.lastSeek,
                speed: player.playbackSpeed,
                isLocal: track.map { player.files.holds($0.id) } ?? false,
                preferences: self.discordPreferences
            )
        }
        var lastSnapshot: DiscordSnapshot?
        for await snapshot in changes {
            guard snapshot != lastSnapshot else { continue }
            let wasPlaying = lastSnapshot?.isPlaying ?? false
            lastSnapshot = snapshot
            guard let snapshot else {
                if discordUser != nil {
                    let preferences = discordPreferences
                    await enqueueDiscord { await DiscordPresenceService.shared.update(track: nil, preferences: preferences) }.value
                }
                continue
            }
            if snapshot.isPlaying {
                discordHasPlayed = true
                discordBackgroundTask.end()
            }
            let track = currentDiscordTrack()
            await enqueueDiscord { await DiscordPresenceService.shared.update(track: track, preferences: snapshot.preferences) }.value
            if wasPlaying, !snapshot.isPlaying, discordInBackground { enterDiscordBackground() }
        }
    }

    private func ensureDiscordListeners() {
        guard !discordListenersAttached else { return }
        discordListenersAttached = true
        Task { [weak self, updates = DiscordPresenceService.shared.stateUpdates] in
            for await state in updates {
                guard let self else { return }
                if discordState != state { discordState = state }
                if state == .signedOut {
                    if discordUser != nil { discordUser = nil }
                } else if discordUser == nil {
                    let generation = discordAuthGeneration
                    let user = await DiscordPresenceService.shared.user
                    if discordAuthGeneration == generation, discordState != .signedOut, discordUser != user { discordUser = user }
                }
            }
        }
        Task { [weak self, revoked = DiscordPresenceService.shared.accessRevoked] in
            for await _ in revoked {
                guard let self else { return }
                let generation = discordAuthGeneration
                guard await DiscordPresenceService.shared.user == nil, discordAuthGeneration == generation else { continue }
                discordUser = nil
                discordState = .signedOut
                showToast("Discord disconnected, sign in again.")
            }
        }
    }

    /// Snapshot of the current track for Discord presence
    private func currentDiscordTrack() -> DiscordTrack? {
        // Don't publish a restored paused track on launch until playback has actually started
        guard !player.isPlayingStorySoundtrack, discordHasPlayed || player.isPlaying, let track = player.current else { return nil }
        return discordTrack(for: track, position: currentPlaybackTime())
    }

    /// Snapshot for the Settings preview card, even before anything has played
    func previewDiscordTrack() -> DiscordTrack? {
        guard !player.isPlayingStorySoundtrack, let track = player.current else { return nil }
        return discordTrack(for: track, position: currentPlaybackTime())
    }

    private func discordTrack(for track: Track, position: Double) -> DiscordTrack {
        DiscordTrack(
            id: track.id,
            title: track.title,
            artists: track.artistNames,
            album: track.album?.name,
            thumbnail: track.thumbnail,
            duration: player.duration > 0 ? player.duration : track.seconds,
            position: position,
            speed: player.playbackSpeed,
            isPlaying: player.isPlaying,
            isBuffering: player.isBuffering,
            capturedAt: Date(),
            isEpisode: track.isEpisode,
            isUpload: track.isUpload,
            isLocal: player.files.holds(track.id)
        )
    }

    private func syncDiscord() {
        let track = currentDiscordTrack()
        let preferences = discordPreferences
        enqueueDiscord { await DiscordPresenceService.shared.update(track: track, preferences: preferences) }
    }

    /// Holds a background assertion while paused so a clear frame or background grace finishes before suspension
    func discordSceneChanged(_ phase: ScenePhase) {
        let active = phase != .background
        let wasBackground = discordInBackground
        discordInBackground = !active
        guard discordUser != nil || hasActiveDiscordConnection || discordListenersAttached else { return }
        if active {
            guard wasBackground else { return }
            discordSceneTask.take()?.cancel()
            discordBackgroundTask.end()
            enqueueDiscord { await DiscordPresenceService.shared.sceneDidChange(active: true) }
            return
        }
        enterDiscordBackground()
    }

    func endDiscordIfPaused() {
        guard !player.isPlaying, hasActiveDiscordConnection else { return }
        discordSceneTask.take()?.cancel()
        flushAndDisconnectDiscord()
    }

    /// Starts clearing presence for app exit, the caller waits on the group with a timeout
    func beginEndingDiscordOnTerminate(in group: DispatchGroup) {
        discordSceneTask.take()?.cancel()
        discordBackgroundTask.end()
        guard hasActiveDiscordConnection else { return }
        group.enter()
        Task.detached(priority: .high) {
            await DiscordPresenceService.shared.clearAndDisconnect()
            group.leave()
        }
    }

    /// Runs sign-in on the app model so closing Settings never touches a detached view environment
    func startDiscordSignIn() {
        guard !discordConnecting else { return }
        ensureDiscordListeners()
        discordAuthGeneration &+= 1
        let generation = discordAuthGeneration
        discordConnecting = true
        discordSignInTask = Task {
            defer {
                if discordAuthGeneration == generation {
                    discordConnecting = false
                    discordSignInTask = nil
                }
            }
            do {
                try await signInDiscord(generation: generation)
            } catch is CancellationError {
                return
            } catch {
                if discordAuthGeneration == generation { showToast("\(sentence(for: error))") }
            }
        }
    }

    func cancelDiscordSignIn() {
        discordSignInTask.take()?.cancel()
        discordAuthGeneration &+= 1
        discordConnecting = false
        enqueueDiscord { await DiscordPresenceService.shared.cancelSignIn() }
    }

    func disconnectDiscord() {
        Task { await signOutDiscord() }
    }

    private func signInDiscord(generation: UInt64) async throws {
        // Wait for any queued sign-out so it can't wipe the new challenge
        await discordControlTask?.value
        guard !Task.isCancelled, discordAuthGeneration == generation else { throw CancellationError() }
        let request = try await DiscordPresenceService.shared.beginSignIn()
        let callbackURL: URL
        do {
            try Task.checkCancellation()
            guard discordAuthGeneration == generation else { throw CancellationError() }
            callbackURL = try await DiscordOAuthSession.authenticate(request: request)
            guard !Task.isCancelled, discordAuthGeneration == generation else { throw CancellationError() }
        } catch {
            if discordAuthGeneration == generation || !discordConnecting {
                enqueueDiscord { await DiscordPresenceService.shared.cancelSignIn() }
            }
            throw error
        }
        let user = try await DiscordPresenceService.shared.completeSignIn(callbackURL: callbackURL)
        try rollBackDiscordSignInIfStale(generation: generation, state: request.state)
        // Read gateway state before committing so cancellation can't leave Discord signed in yet off
        let state = await DiscordPresenceService.shared.state
        try rollBackDiscordSignInIfStale(generation: generation, state: request.state)
        discordUser = user
        discordState = state
        if discordSettingsVisible {
            enqueueDiscord { await DiscordPresenceService.shared.setSettingsVisible(true) }
        }
        if settings.value.discordEnabled {
            syncDiscord()
        } else {
            // Flipping the toggle wakes Observations for a single clean update
            settings.value.discordEnabled = true
        }
    }

    private func rollBackDiscordSignInIfStale(generation: UInt64, state: String) throws {
        guard Task.isCancelled || discordAuthGeneration != generation else { return }
        enqueueDiscord { await DiscordPresenceService.shared.rollbackSignIn(state: state) }
        throw CancellationError()
    }

    private func signOutDiscord() async {
        guard !discordSigningOut else { return }
        discordSigningOut = true
        defer { discordSigningOut = false }
        let wasConnecting = discordConnecting
        discordSignInTask.take()?.cancel()
        discordAuthGeneration &+= 1
        let generation = discordAuthGeneration
        discordConnecting = false
        discordSceneTask.take()?.cancel()
        discordBackgroundTask.end()
        await enqueueDiscord {
            if wasConnecting { await DiscordPresenceService.shared.cancelSignIn() }
            await DiscordPresenceService.shared.signOut()
        }.value
        guard discordAuthGeneration == generation else { return }
        discordUser = nil
        discordState = .signedOut
    }

    func retryDiscord() {
        syncDiscord()
        enqueueDiscord { await DiscordPresenceService.shared.retry() }
    }

    func setDiscordSettingsVisible(_ visible: Bool) {
        discordSettingsVisible = visible
        guard discordUser != nil || discordListenersAttached else { return }
        enqueueDiscord { await DiscordPresenceService.shared.setSettingsVisible(visible) }
    }

    @discardableResult
    private func enqueueDiscord(_ work: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let previous = discordControlTask
        let task = Task {
            await previous?.value
            await work()
        }
        discordControlTask = task
        return task
    }

    private func enterDiscordBackground() {
        discordSceneTask.take()?.cancel()
        guard discordUser != nil || hasActiveDiscordConnection else { return }
        let needsAssertion = !player.isPlaying && discordUser != nil && discordPreferences.enabled && hasActiveDiscordConnection
        let assertion = needsAssertion ? beginDiscordBackgroundTask("DiscordBackgroundFlush") : .invalid
        let priorControl = discordControlTask
        discordSceneTask = Task {
            await priorControl?.value
            defer { discordBackgroundTask.end(matching: assertion) }
            guard !Task.isCancelled, discordInBackground else { return }
            let remaining = UIApplication.shared.backgroundTimeRemaining
            let maxWait: Duration? = if remaining.isFinite, remaining < 3_600 {
                .seconds(max(0, remaining - 3.0))
            } else {
                nil
            }
            await DiscordPresenceService.shared.sceneDidChange(active: false, maxPauseWait: maxWait)
        }
    }

    private func flushAndDisconnectDiscord() {
        let assertion = beginDiscordBackgroundTask("DiscordDisconnect")
        let task = enqueueDiscord { await DiscordPresenceService.shared.clearAndDisconnect() }
        Task {
            await task.value
            discordBackgroundTask.end(matching: assertion)
        }
    }

    private func beginDiscordBackgroundTask(_ name: String) -> UIBackgroundTaskIdentifier {
        discordBackgroundTask.end()
        let id = UIApplication.shared.beginBackgroundTask(withName: name) { self.expireDiscordBackgroundTask() }
        discordBackgroundTask = id
        return id
    }

    private func expireDiscordBackgroundTask() {
        guard discordBackgroundTask != .invalid else { return }
        discordSceneTask.take()?.cancel()
        // End the assertion without blocking the main actor and kick off a best-effort async clear if still paused
        if discordInBackground, !player.isPlaying, hasActiveDiscordConnection {
            enqueueDiscord {
                let shouldClear = await MainActor.run { self.discordInBackground && !self.player.isPlaying }
                guard shouldClear else { return }
                await DiscordPresenceService.shared.clearAndDisconnect()
            }
        }
        discordBackgroundTask.end()
    }
}
