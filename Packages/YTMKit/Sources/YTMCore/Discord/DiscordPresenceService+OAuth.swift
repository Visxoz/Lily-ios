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
        let verified: DiscordUser
        let oldRefreshToken: String?
        do {
            guard attempt == signInAttempt, !Task.isCancelled else { throw CancellationError() }
            verified = try await fetchUser(tokens.accessToken)
            guard attempt == signInAttempt, !Task.isCancelled else { throw CancellationError() }
            oldRefreshToken = session?.refreshToken
            generation &+= 1
            let myGen = generation
            cancelAuxTasks()
            cancelRefreshTask()
            resetGatewayState()
            await disconnectClearingPresence()
            guard generation == myGen, attempt == signInAttempt, !Task.isCancelled else {
                throw CancellationError()
            }
        } catch {
            // Tokens that never reach the Keychain must not stay valid on Discord
            revokeInBackground(tokens.refreshToken.isEmpty ? tokens.accessToken : tokens.refreshToken)
            throw error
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
        if oldRefreshToken != tokens.refreshToken {
            revokeInBackground(oldRefreshToken)
        }
        await applyLatestState()
        return verified
    }

    /// Reverts a sign-in whose caller was cancelled without disturbing a newer pending sign-in attempt
    public func rollbackSignIn(state: String) async {
        ensureLoaded()
        guard sessionOriginState == state else { return }
        await endSession()
    }

    public func signOut() async {
        ensureLoaded()
        pendingChallenge = nil
        signInAttempt &+= 1
        await endSession()
    }

    /// Signs out at once, the clear frame bounded by shutdownTimeout and the revoke left to finish on its own
    private func endSession() async {
        let refreshToken = session?.refreshToken
        generation &+= 1
        let detached = detachActiveSocketForClear()
        clearSignedOutState()
        revokeInBackground(refreshToken)
        if let detached { await sendClearAndClose(detached) }
    }

    /// Unstructured so no caller waits on it or cancels it, the request ends at its own timeout
    private func revokeInBackground(_ token: String?) {
        guard let token, !token.isEmpty else { return }
        let revoke = revokeOAuth
        Task { await revoke(token) }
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
        clearDesiredPresence()
        setState(.signedOut)
    }

    func revokeSession() {
        signInAttempt &+= 1
        generation &+= 1
        clearSignedOutState()
        revokedContinuation.yield()
    }

    /// Rotates only when the rejected token is still current, so concurrent callers share one refresh
    func tokenReplacing(_ rejected: String) async -> RefreshOutcome {
        await ensureFreshAccessToken(forceRefresh: session?.accessToken == rejected)
    }

    /// Coalesces concurrent token refreshes so the same refresh token is never rotated twice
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

    /// Never hands out a token Discord rejected, rate limits and transient failures retry the replacement instead
    func nextGatewayToken(runID: UInt64, generation: UInt64) async -> RefreshOutcome {
        let outcome: RefreshOutcome = if let rejected = rejectedGatewayToken {
            await tokenReplacing(rejected)
        } else {
            await ensureFreshAccessToken()
        }
        guard isCurrentRun(runID, generation: generation) else { return .revoked }
        if case .ready(let token) = outcome, rejectedGatewayToken != nil {
            rejectedGatewayToken = nil
            replacementGatewayToken = token
        }
        return outcome
    }

    /// Replaces a 4004-rejected token once, and stops reconnecting until the user acts if Discord rejects the replacement too
    func handleGatewayAuthFailure(usedToken: String) -> Bool {
        clearResumeState()
        rejectedGatewayToken = usedToken
        guard usedToken != replacementGatewayToken else {
            gaveUp = true
            gaveUpBecauseFatal = true
            setState(.failed(String(localized: "Couldn't sign in to Discord.")))
            return false
        }
        return true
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
            // A refresh of an older session's token, started while a sign-in was installing a new one, must not land on it
            guard myGen == generation, let current = session, current.refreshToken == refreshToken else { return .revoked }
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
            guard myGen == generation, session?.refreshToken == refreshToken else { return .revoked }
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
