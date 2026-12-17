import Foundation
import Observation
import SwiftUI
import UIKit
import YTMCore
import YTMPlayback

private nonisolated struct DiscordSnapshot: Equatable, Sendable {
    let trackID: String?
    let title: String
    let artists: String
    let album: String?
    let thumbnail: String?
    let trackSeconds: Double
    let isEpisode: Bool
    let isUpload: Bool
    let presentations: Int
    let isPlaying: Bool
    let isBuffering: Bool
    let duration: Double
    let lastSeek: Seek
    let speed: Double
    let isLocal: Bool
    let preferences: DiscordPreferences
}

private final class DiscordTaskIDBox {
    var id = UIBackgroundTaskIdentifier.invalid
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
                trackID: track?.id,
                title: track?.title ?? "",
                artists: track?.artistNames ?? "",
                album: track?.album?.name,
                thumbnail: track?.thumbnail,
                trackSeconds: track?.seconds ?? 0,
                isEpisode: track?.isEpisode ?? false,
                isUpload: track?.isUpload ?? false,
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
                endDiscordBackgroundTask()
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

    /// Snapshot of the current track for Discord presence, advancing the seek clock
    private func currentDiscordTrack() -> DiscordTrack? {
        // Don't publish a restored paused track on launch until playback has actually started
        guard !player.isPlayingStorySoundtrack, discordHasPlayed || player.isPlaying, let track = player.current else { return nil }
        return discordTrack(for: track, position: currentPlaybackTime())
    }

    /// Snapshot for the Settings preview card without advancing seek tracking
    func previewDiscordTrack() -> DiscordTrack? {
        guard !player.isPlayingStorySoundtrack, let track = player.current else { return nil }
        return discordTrack(for: track, position: peekPlaybackTime())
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
            discordSceneTask?.cancel()
            discordSceneTask = nil
            endDiscordBackgroundTask()
            enqueueDiscord { await DiscordPresenceService.shared.sceneDidChange(active: true) }
            return
        }
        enterDiscordBackground()
    }

    func endDiscordIfPaused() {
        guard !player.isPlaying, hasActiveDiscordConnection else { return }
        discordSceneTask?.cancel()
        discordSceneTask = nil
        flushAndDisconnectDiscord()
    }

    /// Starts clearing presence for app exit, the caller waits on the group with a timeout
    func beginEndingDiscordOnTerminate(in group: DispatchGroup) {
        discordSceneTask?.cancel()
        discordSceneTask = nil
        endDiscordBackgroundTask()
        guard hasActiveDiscordConnection else { return }
        group.enter()
        Task.detached(priority: .high) {
            await DiscordPresenceService.shared.clearAndDisconnect()
            group.leave()
        }
    }

    /// Runs sign-in on the app model so closing Settings never touches a detached view environment
    func startDiscordSignIn() {
        guard !discordConnecting, discordSignInTask == nil else { return }
        ensureDiscordListeners()
        discordAuthGeneration &+= 1
        let generation = discordAuthGeneration
        discordConnecting = true
        discordSignInTask = Task { [weak self] in
            guard let self else { return }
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
        discordSignInTask?.cancel()
        discordSignInTask = nil
        discordAuthGeneration &+= 1
        discordConnecting = false
        enqueueDiscord { await DiscordPresenceService.shared.cancelSignIn() }
    }

    func disconnectDiscord() {
        guard !discordSigningOut else { return }
        Task { [weak self] in await self?.signOutDiscord() }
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
        let wasConnecting = discordConnecting || discordSignInTask != nil
        discordSignInTask?.cancel()
        discordSignInTask = nil
        discordAuthGeneration &+= 1
        let generation = discordAuthGeneration
        discordConnecting = false
        discordSceneTask?.cancel()
        discordSceneTask = nil
        endDiscordBackgroundTask()
        await enqueueDiscord {
            if wasConnecting { await DiscordPresenceService.shared.cancelSignIn() }
            await DiscordPresenceService.shared.signOut()
        }.value
        guard discordAuthGeneration == generation else { return }
        discordUser = nil
        discordState = .signedOut
    }

    func retryDiscord() {
        let track = currentDiscordTrack()
        let preferences = discordPreferences
        enqueueDiscord {
            await DiscordPresenceService.shared.update(track: track, preferences: preferences)
            await DiscordPresenceService.shared.retry()
        }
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
        discordSceneTask?.cancel()
        discordSceneTask = nil
        guard discordUser != nil || hasActiveDiscordConnection else { return }
        let needsAssertion = !player.isPlaying && discordUser != nil && discordPreferences.enabled && hasActiveDiscordConnection
        let assertion = needsAssertion ? beginDiscordBackgroundTask("DiscordBackgroundFlush") : .invalid
        let priorControl = discordControlTask
        discordSceneTask = Task { [weak self] in
            await priorControl?.value
            guard let self else {
                if assertion != .invalid { UIApplication.shared.endBackgroundTask(assertion) }
                return
            }
            defer { if assertion != .invalid { self.endDiscordBackgroundTask(matching: assertion) } }
            guard !Task.isCancelled, self.discordInBackground else { return }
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
        Task { [weak self] in
            await task.value
            self?.endDiscordBackgroundTask(matching: assertion)
        }
    }

    private func beginDiscordBackgroundTask(_ name: String) -> UIBackgroundTaskIdentifier {
        endDiscordBackgroundTask()
        let box = DiscordTaskIDBox()
        let id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            let expired = box.id
            guard let self else {
                if expired != .invalid { UIApplication.shared.endBackgroundTask(expired) }
                return
            }
            self.expireDiscordBackgroundTask(id: expired)
        }
        box.id = id
        discordBackgroundTask = id
        return id
    }

    private func expireDiscordBackgroundTask(id: UIBackgroundTaskIdentifier) {
        guard id != .invalid, discordBackgroundTask == id else { return }
        discordSceneTask?.cancel()
        discordSceneTask = nil
        // End the assertion without blocking the main actor and kick off a best-effort async clear if still paused
        if discordInBackground, !player.isPlaying, hasActiveDiscordConnection {
            enqueueDiscord { [weak self] in
                let shouldClear = await MainActor.run { self.map { $0.discordInBackground && !$0.player.isPlaying } ?? false }
                guard shouldClear else { return }
                await DiscordPresenceService.shared.clearAndDisconnect()
            }
        }
        endDiscordBackgroundTask(matching: id)
    }

    private func endDiscordBackgroundTask(matching expected: UIBackgroundTaskIdentifier? = nil) {
        let current = discordBackgroundTask
        guard current != .invalid, expected == nil || current == expected else { return }
        UIApplication.shared.endBackgroundTask(current)
        discordBackgroundTask = .invalid
    }
}
