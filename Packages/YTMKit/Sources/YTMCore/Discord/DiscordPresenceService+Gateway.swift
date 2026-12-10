import Foundation
import os

extension DiscordPresenceService {
    func startGateway() {
        guard gatewayTask == nil, session != nil else { return }
        gatewayRunID &+= 1
        let runID = gatewayRunID
        let attempt = generation
        gatewayTask = Task { [weak self] in
            await self?.runGateway(runID: runID, generation: attempt)
        }
    }

    private func runGateway(runID: UInt64, generation: UInt64) async {
        defer {
            if runID == self.gatewayRunID {
                heartbeatTask?.cancel()
                heartbeatTask = nil
                activeSocket = nil
                gatewayTask = nil
                let keepWatching = gaveUp && !gaveUpBecauseFatal && session != nil && needsActiveConnection && isSceneActive
                if keepWatching {
                    ensureNetworkWatcherRunning()
                } else {
                    stopNetworkWatcher()
                }
            }
        }
        var prefetchedToken: String?
        while isCurrentRun(runID, generation: generation) {
            let needsConnection = needsActiveConnection || (latestPreferences.enabled && isSceneActive && lastSentActivity != nil)
            guard needsConnection else {
                setState(.idle)
                return
            }
            if let deadline = rateLimitedUntil, monotonicNow() < deadline {
                setState(.connecting)
                await sleepRateLimit(until: deadline)
                guard isCurrentRun(runID, generation: generation) else { return }
            }
            guard let url = DiscordGateway.gatewayURL(resumeURL: resumeState?.resumeURL) else {
                gaveUp = true
                gaveUpBecauseFatal = true
                setState(.failed(String(localized: "Discord's gateway address couldn't be read.")))
                return
            }
            setState(.connecting)
            receivedReadyThisAttempt = false
            let accessToken: String
            switch await nextGatewayToken(prefetched: &prefetchedToken, runID: runID, generation: generation) {
            case .ready(let token):
                accessToken = token
            case .revoked:
                return
            case .rateLimited(let wait):
                await sleepRateLimit(until: monotonicNow() + wait)
                continue
            case .transientFailure:
                if await handleTransientFailure() { continue }
                return
            }
            let socket: any DiscordSocket
            do {
                socket = try socketFactory.connect(to: url)
            } catch {
                clearResumeState()
                if await handleTransientFailure() { continue }
                return
            }
            activeSocketID &+= 1
            let socketID = activeSocketID
            activeSocket = socket
            forcedReconnectCode = nil
            timedOutSocketID = nil
            awaitingAck = false
            heartbeatInterval = nil
            lastAckAt = monotonicNow()

            let outcome = await runSocketSession(socket: socket, socketID: socketID, accessToken: accessToken)
            heartbeatTask?.cancel()
            heartbeatTask = nil
            if activeSocketID == socketID { activeSocket = nil }
            heartbeatInterval = nil
            awaitingAck = false
            guard isCurrentRun(runID, generation: generation) else { return }
            if await !handleOutcome(
                outcome, usedToken: accessToken, runID: runID, generation: generation, prefetchedToken: &prefetchedToken
            ) {
                return
            }
        }
    }

    func isCurrentRun(_ runID: UInt64, generation: UInt64) -> Bool {
        !Task.isCancelled && runID == gatewayRunID && generation == self.generation && session != nil
    }

    private func handleOutcome(
        _ outcome: SessionOutcome, usedToken: String, runID: UInt64, generation: UInt64, prefetchedToken: inout String?
    ) async -> Bool {
        switch outcome {
        case .cancelled:
            return false
        case .reconnectImmediately:
            if !receivedReadyThisAttempt {
                clearResumeState()
                guard recordPreReadyFailure(message: String(localized: "Couldn't connect to Discord.")) else {
                    return false
                }
                await sleepInterruptibly(for: config.minBackoff)
            }
            return true
        case .invalidSession(let resumable):
            Self.log.warning("Discord gateway invalid session (resumable: \(resumable))")
            if !resumable { clearResumeState() }
            if !receivedReadyThisAttempt {
                guard recordPreReadyFailure(message: String(localized: "Couldn't connect to Discord.")) else {
                    return false
                }
            }
            await sleepInterruptibly(for: config.invalidSessionDelay())
            return true
        case .closed(let code):
            if !receivedReadyThisAttempt { clearResumeState() }
            return await handleCloseCode(
                code, usedToken: usedToken, runID: runID, generation: generation, prefetchedToken: &prefetchedToken
            )
        case .failed:
            if !receivedReadyThisAttempt { clearResumeState() }
            return await handleTransientFailure()
        }
    }

    private func handleCloseCode(
        _ code: Int, usedToken: String, runID: UInt64, generation: UInt64, prefetchedToken: inout String?
    ) async -> Bool {
        Self.log.warning("Discord gateway closed with code \(code)")
        switch DiscordGateway.closeAction(for: code) {
        case .authenticationFailed:
            return await handleGatewayAuthFailure(
                usedToken: usedToken, runID: runID, generation: generation, prefetchedToken: &prefetchedToken
            )
        case .fatal(let message):
            clearResumeState()
            gaveUp = true
            gaveUpBecauseFatal = true
            setState(.failed(message))
            return false
        case .rateLimited:
            setState(.connecting)
            await sleepRateLimit(until: monotonicNow() + config.rateLimitCooldown)
            return true
        case .resumeImmediately:
            if !receivedReadyThisAttempt {
                guard recordPreReadyFailure(message: String(localized: "Couldn't reach Discord (\(code)).")) else {
                    return false
                }
                await sleepInterruptibly(for: config.minBackoff)
                return true
            }
            if quickResumeFailures > 0 {
                let wait = DiscordGateway.backoff(
                    attempt: quickResumeFailures - 1, base: config.minBackoff, cap: config.maxBackoff
                )
                await sleepInterruptibly(for: wait)
            }
            quickResumeFailures += 1
            return true
        case .freshIdentify:
            clearResumeState()
            guard recordPreReadyFailure(message: String(localized: "Couldn't connect to Discord (\(code)).")) else {
                return false
            }
            await sleepInterruptibly(for: config.minBackoff)
            return true
        case .backoff:
            // Discord invalidates sessions on 1000 and 1001, so skip a doomed resume round-trip
            if code == 1000 || code == 1001 {
                clearResumeState()
            }
            return await handleTransientFailure(closeCode: code)
        }
    }

    func recordPreReadyFailure(message: String) -> Bool {
        guard !receivedReadyThisAttempt else { return true }
        preReadyFailures += 1
        if preReadyFailures >= config.maxPreReadyFailures {
            gaveUp = true
            setState(.failed(message))
            return false
        }
        return true
    }

    private func runSocketSession(socket: any DiscordSocket, socketID: UInt64, accessToken: String) async -> SessionOutcome {
        let handshakeTimeout = config.handshakeTimeout
        let handshakeTask: Task<Void, Never>? = if handshakeTimeout > .zero {
            Task { [weak self] in
                try? await Task.sleep(for: handshakeTimeout)
                guard !Task.isCancelled else { return }
                await self?.handleHandshakeTimeout(socketID: socketID)
            }
        } else {
            nil
        }
        defer { handshakeTask?.cancel() }

        while !Task.isCancelled {
            let message: DiscordSocketMessage
            do {
                message = try await socket.receive()
            } catch {
                if Task.isCancelled { return .cancelled }
                if timedOutSocketID == socketID {
                    timedOutSocketID = nil
                    return .failed
                }
                if let code = forcedReconnectCode {
                    forcedReconnectCode = nil
                    return .closed(code)
                }
                if let close = error as? DiscordSocketClose { return .closed(close.code) }
                Self.log.warning("Discord gateway receive failed: \(error.localizedDescription)")
                return .failed
            }
            switch DiscordGateway.parse(message, decoder: gatewayDecoder) {
            case .hello(let intervalMs):
                let interval = Duration.milliseconds(max(intervalMs, 50))
                heartbeatInterval = interval
                awaitingAck = false
                lastAckAt = monotonicNow()
                startHeartbeat(socket: socket, socketID: socketID, interval: interval)
                let frame: String?
                if let resume = resumeState {
                    frame = DiscordGateway.resume(
                        accessToken: accessToken, sessionID: resume.sessionID, seq: resume.sequence, encoder: gatewayEncoder
                    )
                } else {
                    frame = DiscordGateway.identify(
                        accessToken: accessToken,
                        fingerprint: DiscordFingerprint.current,
                        encoder: gatewayEncoder
                    )
                }
                if await !sendFrame(frame, on: socket) { return .failed }
            case .heartbeatRequest:
                if await !sendFrame(DiscordGateway.heartbeat(seq: lastSequence), on: socket) { return .failed }
            case .heartbeatAck:
                awaitingAck = false
                lastAckAt = monotonicNow()
                quickResumeFailures = 0
            case .ready(let seq, let sessionID, let resumeURL):
                handshakeTask?.cancel()
                if let seq { lastSequence = seq }
                resumeState = DiscordResumeState(sessionID: sessionID, resumeURL: resumeURL, sequence: lastSequence ?? 0)
                lastSentActivity = nil
                lastSentStatus = nil
                markConnected()
                if desiredActivity != nil {
                    pendingSend = true
                    await sendPresenceNow(force: true)
                } else {
                    pendingSend = false
                }
            case .resumed(let seq):
                handshakeTask?.cancel()
                if let seq {
                    lastSequence = seq
                    resumeState?.sequence = seq
                }
                markConnected()
                pendingSend = true
                await sendPresenceNow(force: true)
            case .dispatch(let seq):
                if let seq {
                    lastSequence = seq
                    resumeState?.sequence = seq
                }
            case .reconnect:
                socket.close(code: 4000)
                return .reconnectImmediately
            case .invalidSession(let resumable):
                // Code 1000 invalidates a resumable session on Discord, so use 4000 when resumable
                socket.close(code: resumable ? 4000 : 1000)
                return .invalidSession(resumable: resumable)
            case .ignored:
                break
            }
        }
        return .cancelled
    }

    private func sendFrame(_ frame: String?, on socket: any DiscordSocket) async -> Bool {
        guard let frame else { return true }
        do {
            try await socket.send(frame)
            return true
        } catch {
            return false
        }
    }

    private func handleHandshakeTimeout(socketID: UInt64) {
        guard activeSocketID == socketID, activeSocket != nil, !receivedReadyThisAttempt else { return }
        Self.log.warning("Discord gateway handshake timed out, dropping socket")
        timedOutSocketID = socketID
        activeSocket?.close(code: 4000)
    }

    private func markConnected() {
        receivedReadyThisAttempt = true
        resetFailureState()
        rateLimitedUntil = nil
        stopNetworkWatcher()
        setState(.connected)
    }

    func handleTransientFailure(closeCode: Int? = nil) async -> Bool {
        if !receivedReadyThisAttempt {
            let message = if let closeCode {
                String(localized: "Couldn't reach Discord (\(closeCode)).")
            } else {
                String(localized: "Couldn't reach Discord.")
            }
            guard recordPreReadyFailure(message: message) else { return false }
        } else {
            preReadyFailures = 0
        }
        let wait = DiscordGateway.backoff(attempt: backoffAttempt, base: config.minBackoff, cap: config.maxBackoff)
        backoffAttempt += 1
        await sleepInterruptibly(for: wait)
        return true
    }

    private func startHeartbeat(socket: any DiscordSocket, socketID: UInt64, interval: Duration) {
        heartbeatTask?.cancel()
        let firstWait = config.heartbeatJitter(interval)
        let tolerance = min(interval * 0.1, .seconds(2))
        heartbeatTask = Task { [weak self] in
            if firstWait > .zero { try? await Task.sleep(for: firstWait) }
            while !Task.isCancelled {
                guard let self, await self.sendHeartbeat(socket: socket, socketID: socketID, interval: interval) else {
                    return
                }
                try? await Task.sleep(for: interval, tolerance: tolerance)
            }
        }
    }

    private func sendHeartbeat(socket: any DiscordSocket, socketID: UInt64, interval: Duration) async -> Bool {
        guard activeSocketID == socketID, activeSocket != nil else { return false }
        if awaitingAck || monotonicNow() - lastAckAt > interval + config.ackGrace {
            Self.log.warning("Discord heartbeat ACK missed, dropping zombie socket")
            forceReconnect(code: 4000, socketID: socketID)
            return false
        }
        let frame = DiscordGateway.heartbeat(seq: lastSequence)
        awaitingAck = true
        do {
            try await socket.send(frame)
            return true
        } catch {
            forceReconnect(code: 4000, socketID: socketID)
            return false
        }
    }

    func forceReconnect(code: Int, socketID: UInt64? = nil) {
        guard activeSocket != nil else { return }
        if let socketID, activeSocketID != socketID { return }
        forcedReconnectCode = code
        activeSocket?.close(code: code)
    }

    func sleepInterruptibly(for duration: Duration) async {
        guard duration > .zero else { return }
        ensureNetworkWatcherRunning()
        let task = Task<Void, Never> { _ = try? await Task.sleep(for: duration) }
        backoffSleepTask = task
        await awaitTask(task)
        if backoffSleepTask == task { backoffSleepTask = nil }
    }

    func sleepRateLimit(until deadline: ContinuousClock.Instant) async {
        rateLimitedUntil = deadline
        let remaining = deadline - monotonicNow()
        guard remaining > .zero else {
            rateLimitedUntil = nil
            return
        }
        let task = Task<Void, Never> { _ = try? await Task.sleep(for: remaining) }
        rateLimitSleepTask = task
        await awaitTask(task)
        if rateLimitSleepTask == task { rateLimitSleepTask = nil }
        if !Task.isCancelled, rateLimitedUntil == deadline { rateLimitedUntil = nil }
    }

    private func awaitTask(_ task: Task<Void, Never>) async {
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func wakeBackoff() {
        if let rateLimitedUntil, monotonicNow() < rateLimitedUntil { return }
        backoffSleepTask?.cancel()
        backoffSleepTask = nil
    }
}
