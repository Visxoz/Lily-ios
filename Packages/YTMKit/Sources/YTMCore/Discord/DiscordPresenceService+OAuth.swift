import Foundation
import os

extension DiscordPresenceService {
    public func beginSignIn() throws -> DiscordOAuthRequest {
        ensureLoaded()
        signInAttempt &+= 1
        do {
            let (request, challenge) = try DiscordOAuth.makeAuthorizeRequest(
                applicationID: Self.applicationID,
                redirectURI: Self.redirectURI,
                callbackScheme: Self.callbackScheme
            )
            pendingChallenge = challenge
            return request
        } catch let error as DiscordOAuthError {
            throw mapSignInError(error)
        }
    }

    public func cancelSignIn() {
        pendingChallenge = nil
        signInAttempt &+= 1
    }

    public func completeSignIn(callbackURL: URL) async throws -> DiscordUser {
        ensureLoaded()
        guard let challenge = pendingChallenge else {
            throw YTMError(.refused, String(localized: "Discord sign-in expired, try again."))
        }
        pendingChallenge = nil
        let code: String
        do {
            code = try DiscordOAuth.parseCallback(callbackURL, expected: challenge)
        } catch let error as DiscordOAuthError {
            throw mapSignInError(error)
        }
        signInAttempt &+= 1
        let attempt = signInAttempt
        let tokens: DiscordTokenResponse
        do {
            tokens = try await exchangeOAuth(code, challenge.verifier, challenge.redirectURI)
        } catch let error as DiscordOAuthError {
            throw mapSignInError(error)
        }
        guard attempt == signInAttempt, !Task.isCancelled else { throw CancellationError() }
        let verified = try await fetchUser(tokens.accessToken)
        guard attempt == signInAttempt, !Task.isCancelled else { throw CancellationError() }
        let oldRefreshToken = session?.refreshToken
        generation &+= 1
        let myGen = generation
        let shouldClear = lastSentActivity != nil
        let detached = detachActiveSocketForClear()
        cancelAllTasks()
        cancelRefreshTask()
        resetGatewayState()
        desiredActivity = nil
        pendingSend = false
        sendingPresenceSocketID = nil
        if session != nil { setState(.idle) }
        if let detached {
            await sendClearAndClose(
                socket: detached.socket, wasConnected: detached.wasConnected && shouldClear, status: detached.status
            )
        }
        await assetCache.clear()
        guard generation == myGen, attempt == signInAttempt, !Task.isCancelled else {
            throw CancellationError()
        }
        let lifetime = tokenLifetime(for: tokens.expiresIn)
        let expiresAt = now().addingTimeInterval(lifetime)
        let created = Session(
            accessToken: tokens.accessToken,
            refreshToken: tokens.refreshToken,
            expiresAt: expiresAt,
            user: verified,
            lifetime: lifetime
        )
        session = created
        sessionOriginState = challenge.state
        tokenRefreshBackoffUntil = nil
        loadedSession = true
        persistSession(created)
        setState(.idle)
        if let oldRefreshToken, !oldRefreshToken.isEmpty, oldRefreshToken != tokens.refreshToken {
            let revoke = revokeOAuth
            Task { await revoke(oldRefreshToken) }
        }
        await applyLatestState()
        return verified
    }

    /// Reverts a sign-in whose caller was cancelled without disturbing a newer pending sign-in attempt
    public func rollbackSignIn(state: String) async {
        ensureLoaded()
        guard sessionOriginState == state else { return }
        let oldRefreshToken = session?.refreshToken
        generation &+= 1
        let myGen = generation
        let shouldClear = lastSentActivity != nil
        let detached = detachActiveSocketForClear()
        clearSignedOutState()
        await finishSignOut(detached: detached, shouldClear: shouldClear, refreshToken: oldRefreshToken)
        guard generation == myGen else { return }
        await assetCache.clear()
    }

    public func signOut() async {
        ensureLoaded()
        pendingChallenge = nil
        let oldRefreshToken = session?.refreshToken
        signInAttempt &+= 1
        generation &+= 1
        let myGen = generation
        let shouldClear = lastSentActivity != nil
        let detached = detachActiveSocketForClear()
        clearSignedOutState()
        await finishSignOut(detached: detached, shouldClear: shouldClear, refreshToken: oldRefreshToken)
        guard generation == myGen else { return }
        await assetCache.clear()
    }

    /// Runs socket clear and token revoke concurrently within shutdownTimeout so sign-out never hangs offline
    func finishSignOut(detached: DetachedSocket?, shouldClear: Bool, refreshToken: String?) async {
        let hasRevoke = refreshToken.map { !$0.isEmpty } ?? false
        guard detached != nil || hasRevoke else { return }
        let timeout = config.shutdownTimeout
        let revoke = revokeOAuth
        await withTaskGroup(of: Bool.self) { group in
            var pendingWork = 0
            if let detached {
                pendingWork += 1
                group.addTask {
                    await self.sendClearAndClose(
                        socket: detached.socket, wasConnected: detached.wasConnected && shouldClear, status: detached.status
                    )
                    return true
                }
            }
            if let refreshToken, !refreshToken.isEmpty {
                pendingWork += 1
                group.addTask {
                    await revoke(refreshToken)
                    return true
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            var completed = 0
            while completed < pendingWork, let finishedWork = await group.next() {
                if finishedWork {
                    completed += 1
                } else {
                    detached?.socket.close(code: 1000)
                    break
                }
            }
            group.cancelAll()
        }
    }

    func cancelRefreshTask() {
        refreshTaskID &+= 1
        refreshTask?.cancel()
        refreshTask = nil
    }

    func clearSignedOutState() {
        cancelAllTasks()
        cancelRefreshTask()
        session = nil
        sessionOriginState = nil
        tokenRefreshBackoffUntil = nil
        loadedSession = true
        persistSession(nil)
        resetGatewayState()
        desiredActivity = nil
        pendingSend = false
        sendingPresenceSocketID = nil
        setState(.signedOut)
    }

    func revokeSession() {
        signInAttempt &+= 1
        generation &+= 1
        let myGen = generation
        clearSignedOutState()
        revokedContinuation.yield()
        cacheClearTask?.cancel()
        cacheClearTask = Task { [weak self] in
            await self?.clearAssetCacheIfCurrent(generation: myGen)
        }
    }

    private func clearAssetCacheIfCurrent(generation: UInt64) async {
        guard generation == self.generation else { return }
        await assetCache.clear()
    }

    /// Coalesces concurrent token refreshes so gateway and artwork never rotate the same refresh token twice
    func ensureFreshAccessToken(forceRefresh: Bool = false) async -> RefreshOutcome {
        ensureLoaded()
        guard let current = session else { return .revoked }
        if !forceRefresh {
            if current.expiresAt > now().addingTimeInterval(effectiveRefreshBuffer(for: current)) {
                return .ready(current.accessToken)
            }
            if let backoffUntil = tokenRefreshBackoffUntil,
               monotonicNow() < backoffUntil,
               current.expiresAt > now().addingTimeInterval(60)
            {
                return .ready(current.accessToken)
            }
        }
        let outcome: RefreshOutcome
        if let existing = refreshTask, refreshTaskGeneration == generation {
            outcome = await existing.value
        } else {
            guard DiscordOAuth.isSafeToken(current.refreshToken) else {
                revokeSession()
                return .revoked
            }
            let myGen = generation
            refreshTaskID &+= 1
            let taskID = refreshTaskID
            let refreshToken = current.refreshToken
            let task = Task<RefreshOutcome, Never> { [weak self] in
                guard let self else { return .transientFailure }
                return await self.performTokenRefresh(refreshToken: refreshToken, generation: myGen, taskID: taskID)
            }
            refreshTask = task
            refreshTaskGeneration = myGen
            outcome = await task.value
        }
        if !forceRefresh, isProactiveFallback(outcome),
           let latest = session, latest.expiresAt > now().addingTimeInterval(60)
        {
            if case .rateLimited(let wait) = outcome {
                let until = monotonicNow() + wait
                tokenRefreshBackoffUntil = tokenRefreshBackoffUntil.map { max($0, until) } ?? until
            }
            return .ready(latest.accessToken)
        }
        return outcome
    }

    func nextGatewayToken(prefetched: inout String?, runID: UInt64, generation: UInt64) async -> RefreshOutcome {
        if let token = prefetched {
            prefetched = nil
            return .ready(token)
        }
        let outcome = await ensureFreshAccessToken()
        guard isCurrentRun(runID, generation: generation) else { return .revoked }
        return outcome
    }

    func handleGatewayAuthFailure(
        usedToken: String, runID: UInt64, generation: UInt64, prefetchedToken: inout String?
    ) async -> Bool {
        clearResumeState()
        let outcome: RefreshOutcome = if let current = session?.accessToken, current != usedToken {
            .ready(current)
        } else {
            await ensureFreshAccessToken(forceRefresh: true)
        }
        switch outcome {
        case .ready(let token):
            guard isCurrentRun(runID, generation: generation) else { return false }
            guard recordPreReadyFailure(message: String(localized: "Couldn't sign in to Discord.")) else {
                return false
            }
            prefetchedToken = token
            if preReadyFailures > 1 {
                await sleepInterruptibly(for: config.minBackoff)
            }
            return true
        case .revoked:
            return false
        case .rateLimited(let wait):
            guard isCurrentRun(runID, generation: generation) else { return false }
            setState(.connecting)
            await sleepRateLimit(until: monotonicNow() + wait)
            return true
        case .transientFailure:
            guard isCurrentRun(runID, generation: generation) else { return false }
            return await handleTransientFailure()
        }
    }

    func refreshTokenAfterAsset401(usedToken: String, generation: UInt64) async -> String? {
        if let current = session?.accessToken, current != usedToken {
            return current
        }
        guard case .ready(let token) = await ensureFreshAccessToken(forceRefresh: true),
              generation == self.generation
        else { return nil }
        return token
    }

    private func performTokenRefresh(refreshToken: String, generation myGen: UInt64, taskID: UInt64) async -> RefreshOutcome {
        // Clear synchronously on actor exit so interleaving callers never join a finished task
        defer {
            if refreshTaskID == taskID {
                refreshTask = nil
            }
        }
        do {
            let response = try await refreshOAuth(refreshToken)
            guard myGen == generation, let current = session else { return .revoked }
            guard DiscordOAuth.isSafeToken(response.accessToken) else { return .transientFailure }
            if !response.refreshToken.isEmpty, !DiscordOAuth.isSafeToken(response.refreshToken) {
                return .transientFailure
            }
            let nextRefresh = response.refreshToken.isEmpty ? current.refreshToken : response.refreshToken
            let lifetime = tokenLifetime(for: response.expiresIn)
            let nextExpiry = now().addingTimeInterval(lifetime)
            let updated = Session(
                accessToken: response.accessToken,
                refreshToken: nextRefresh,
                expiresAt: nextExpiry,
                user: current.user,
                lifetime: lifetime
            )
            session = updated
            tokenRefreshBackoffUntil = nil
            persistSession(updated)
            return .ready(updated.accessToken)
        } catch DiscordOAuthError.invalidGrant {
            guard myGen == generation, session != nil else { return .revoked }
            revokeSession()
            return .revoked
        } catch DiscordOAuthError.rateLimited(let wait) {
            Self.log.warning("Discord token refresh rate limited")
            return .rateLimited(wait)
        } catch is CancellationError {
            return .transientFailure
        } catch {
            Self.log.warning("Discord token refresh failed transiently, keeping session")
            return .transientFailure
        }
    }

    private func tokenLifetime(for expiresIn: Int) -> TimeInterval {
        expiresIn > 0 ? max(TimeInterval(expiresIn), 60) : Session.defaultLifetime
    }

    private func effectiveRefreshBuffer(for session: Session) -> TimeInterval {
        guard let lifetime = session.lifetime, lifetime > 0 else { return refreshBufferSeconds }
        return min(refreshBufferSeconds, lifetime / 2)
    }

    private func isProactiveFallback(_ outcome: RefreshOutcome) -> Bool {
        switch outcome {
        case .transientFailure, .rateLimited: true
        case .ready, .revoked: false
        }
    }

    private var refreshBufferSeconds: TimeInterval {
        let parts = config.refreshBuffer.components
        return Double(parts.seconds) + Double(parts.attoseconds) * 1e-18
    }

    private func mapSignInError(_ error: DiscordOAuthError) -> any Error {
        switch error {
        case .accessDenied:
            CancellationError()
        case .stateMismatch:
            YTMError(.refused, String(localized: "Discord sign-in couldn't be verified, try again."))
        case .invalidGrant:
            YTMError(.refused, String(localized: "Discord didn't accept that sign-in, try again."))
        case .rateLimited:
            YTMError(.http, String(localized: "Discord is limiting requests, try again in a moment."), status: 429)
        case .network(let message):
            YTMError(.network, message)
        }
    }
}
