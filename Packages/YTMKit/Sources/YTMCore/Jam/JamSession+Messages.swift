import Foundation

extension JamSession {
    /// WELCOME and HOST_BACK come from the relay, wait for the host's own view of the room
    struct Recovery: Sendable {
        let returningHost: Bool
        var roster: JamMessage?
        var queue: JamMessage?
        var state: JamState?

        mutating func accept(_ message: JamMessage, at now: Int64) -> (returningHost: Bool, roster: JamMessage, queue: JamMessage, state: JamState)? {
            switch message {
            case .roster: roster = message
            case .queue:
                queue = message
                state = nil
            case .state(let latest): state = latest
            default: return nil
            }
            guard let roster, let queue, case .queue(let revision, let entries) = queue,
                  let state, state.queueRev == revision, state.target(at: now, duration: 0) != nil,
                  entries.isEmpty ? state.entryID == 0 && !state.playing : entries.contains(where: { $0.entryID == state.entryID })
            else { return nil }
            return (returningHost, roster, queue, state)
        }
    }

    public func approve(_ slot: UInt8) {
        guard host?.approve(slot) == true else { return }
        // Otherwise it goes when the relay repeats their knock
        if welcomed { enqueue(.approve(slot)) }
    }

    public func deny(_ slot: UInt8) {
        guard host?.pending.contains(slot) == true else { return }
        left(slot)
        if welcomed { enqueue(.deny(slot)) }
    }

    public func remove(_ slot: UInt8) {
        guard host?.remove(slot) == true else { return }
        removals.insert(slot)
        outbox.discard(slot)
        emit(.left(slot))
        if welcomed { enqueue(.kick(slot)) }
    }

    public func lock(_ on: Bool) {
        guard host != nil else { return }
        host?.lock(on)
        if on, let pending = host?.pending {
            for slot in pending { left(slot) }
        }
        emit(.locked(on))
        if welcomed { enqueue(.lock(on)) }
    }

    public func send(_ message: JamMessage, to slot: UInt8? = nil) {
        guard welcomed else { return }
        do {
            if let host, message.fromHost {
                let slots = host.recipients.filter { slot == nil || slot == $0 }
                guard !slots.isEmpty else { return }
                try outbox.publish(message, to: slots)
                write()
            } else if let cipher = guest?.cipher, case .request(_, let action) = message, slot == nil || slot == 0 {
                guard guest?.hostAway == false, guest?.authenticated == true || action == .resync else { return }
                guard guest?.budget.take(at: JamClock.ticks) == true else {
                    if action == .resync, guest?.recovery != nil { return }
                    return emit(.message(.refused(.limit), from: 0))
                }
                let bytes = try cipher.seal(message.encoded(), sequence: &sequence)
                enqueue(.toHost(bytes))
            }
        } catch {
            finish(.unavailable)
        }
    }

    func receive(_ data: Data, on id: UInt32) {
        guard active(id) else { return }
        let now = JamClock.ticks
        guard inbound.accept(at: now) else { return finish(.flooding) }
        guard let frame = try? JamFrame(data) else { return finish(.unavailable) }
        switch frame {
        // A busy relay turns away returning phones too, but still holds their place
        case .closed(let reason) where (reason == .full || reason == .flooding) && !welcomed && established && (host != nil || guest?.token != nil):
            dropped(id)
        case .closed(let reason):
            // The relay denies a guest who comes back after it gave their place up, which isn't the host's doing
            finish(reason == .denied && guest?.token != nil ? .expired : reason)
        case .wait where !welcomed && guest != nil && guest?.token == nil:
            guard jobs[.open] != nil else { return finish(.unavailable) }
            ready()
            deadline(.approval, after: .seconds(120), reason: .denied)
            emit(.waiting)
        case .welcome(let slot, let relay, let token, let flags) where !welcomed:
            welcome(slot: slot, relay: relay, token: token, flags: flags, now: now)
        case .time(let sent, let relay) where welcomed:
            if samples.remove(sent) != nil {
                clock.withLock { $0.sample(sent: sent, received: now, relay: relay) }
                // The first TIME reply follows the entire replay, even if we missed a LEFT on the old socket
                if let missing = host?.missing {
                    for slot in missing { left(slot) }
                }
            }
        case _ where !welcomed: finish(.unavailable)
        case _ where host != nil: handleHost(frame, now: now)
        default: handleGuest(frame, now: now)
        }
    }

    private func welcome(slot: UInt8, relay: Int64, token: JamToken, flags: UInt8, now: Int64) {
        guard (host != nil) == (slot == 0) else { return finish(.unavailable) }
        let returning = established
        let resuming = guest?.token != nil
        if let previous = guest?.slot, previous != slot { return finish(.unavailable) }
        ready()
        welcomed = true
        clock.withLock { $0.reset(seed: relay, at: now) }
        if let host {
            if returning && flags & 4 != 0 { return finish(.hostGone) }
            if returning { self.host?.beginReplay() }
            confirmed()
            emit(.hosting(host.invite))
            if host.locked && flags & 2 == 0 { enqueue(.lock(true)) }
            if flags & 2 != 0 { self.host?.lock(true) }
            emit(.locked(self.host?.locked == true))
        } else {
            cancelDeadline(.approval)
            cancelDeadline(.resume)
            guest?.token = token
            guest?.slot = slot
            awaitConnection()
            if flags & 1 == 0 {
                waitForHost()
            } else if resuming {
                resync()
            }
        }
        if welcomed { sampleClock() }
    }

    private func handleHost(_ frame: JamFrame, now: Int64) {
        switch frame {
        case .knocked(let slot, let key, let sealed):
            let wasLocked = host?.locked
            switch host?.knock(slot: slot, guestKey: key, sealed: sealed) {
            case .ask(let member): emit(.knock(member))
            case .deny: enqueue(.deny(slot))
            case .approve: enqueue(.approve(slot))
            default: break
            }
            if wasLocked == false && host?.locked == true { emit(.locked(true)) }
        case .joined(let slot, let key):
            if removals.contains(slot) { return enqueue(.kick(slot)) }
            if let member = host?.joined(slot, guestKey: key) { emit(.joined(member)) }
        case .away(let slot):
            if removals.contains(slot) { return enqueue(.kick(slot)) }
            if host?.away(slot) == true {
                outbox.discard(slot)
                emit(.away(slot))
            }
        case .left(let slot):
            removals.remove(slot)
            left(slot)
        case .locked:
            host?.lock(true)
            emit(.locked(true))
        case .from(let slot, let bytes):
            do {
                if let message = try host?.request(bytes, from: slot, now: now) {
                    emit(.message(message, from: slot))
                }
            } catch {
                remove(slot)
            }
        default: finish(.unavailable)
        }
    }

    private func left(_ slot: UInt8) {
        if host?.remove(slot) == true {
            outbox.discard(slot)
            emit(.left(slot))
        }
    }

    private func handleGuest(_ frame: JamFrame, now: Int64) {
        switch frame {
        case .hostAway:
            waitForHost()
        case .hostBack:
            // A new host socket can replace the old one before the relay sees it close
            if guest?.recovery == nil { waitForHost() }
            if guest?.hostAway == true { resync() }
        case .fromHost(let sealed):
            guard guest?.inbound.accept(at: now) == true else { return finish(.flooding) }
            guard guest?.hostAway == false else { return }
            guard let bytes = try? guest?.cipher?.open(sealed), let message = try? JamMessage.decode(bytes),
                  message.fromHost, let slot = guest?.slot
            else {
                if guest?.failures.accept(at: now) != true { finish(.unavailable) }
                return
            }
            if case .roster(_, _, let recipient?) = message, recipient != slot { return finish(.unavailable) }
            if guest?.recovery != nil {
                guard let now = relayNowMs, let snapshot = guest?.recovery?.accept(message, at: now) else { return }
                guest?.recovery = nil
                confirmed()
                guest?.authenticated = true
                emit(snapshot.returningHost ? .hostBack : .connected)
                emit(.message(snapshot.roster, from: 0))
                emit(.message(snapshot.queue, from: 0))
                emit(.message(.state(snapshot.state), from: 0))
                return
            }
            if guest?.authenticated == false {
                confirmed()
                guest?.authenticated = true
                emit(.connected)
            }
            emit(.message(message, from: 0))
        default: finish(.unavailable)
        }
    }

    private func waitForHost() {
        guard guest?.hostAway == false else { return }
        let returning = guest?.authenticated == true || guest?.recovery?.returningHost == true
        guest?.cipher?.hostWentAway()
        guest?.recovery = Recovery(returningHost: returning)
        guest?.authenticated = false
        guest?.hostAway = true
        jobs.removeValue(forKey: .resync)?.cancel()
        outbox.clear()
        awaitConnection()
        emit(.hostAway)
    }

    private func resync() {
        if guest?.recovery == nil { guest?.recovery = Recovery(returningHost: false) }
        guest?.hostAway = false
        send(.request(entryID: 0, action: .resync))
        guard jobs[.resync] == nil else { return }
        // It may be over a limit here or at the host, and nothing else would ask again
        jobs[.resync] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { await self?.retryResync() }
        }
    }

    private func retryResync() {
        guard !Task.isCancelled else { return }
        jobs[.resync] = nil
        resync()
    }

    func sampleClock() {
        jobs[.sample]?.cancel()
        samples.removeAll(keepingCapacity: true)
        clock.withLock { $0.reset(at: JamClock.ticks) }
        jobs[.sample] = Task { [weak self] in
            for index in 0..<4 {
                if index != 0 { try? await Task.sleep(for: .milliseconds(200)) }
                guard !Task.isCancelled else { return }
                if await self?.probe() != true {
                    if index == 0, await self?.host?.missing.isEmpty == false {
                        // A flurry of reconnects can use the whole clock budget
                        try? await Task.sleep(for: .seconds(15))
                        if !Task.isCancelled { _ = await self?.probe() }
                    }
                    return
                }
            }
        }
    }

    private func probe() -> Bool {
        let now = JamClock.ticks
        guard !Task.isCancelled, welcomed, timeBudget.take(at: now) else { return false }
        samples.insert(now)
        enqueue(.time(now))
        return true
    }
}

extension JamState {
    /// Relay times can be wrong even on a genuine message
    package func target(at now: Int64, duration: Double) -> Double? {
        let (age, overflow) = now.subtractingReportingOverflow(atRelayMs)
        guard !overflow, (-10_000...86_400_000).contains(age) else { return nil }
        let (ms, exceeds) = Int64(positionMs).addingReportingOverflow(playing ? age : 0)
        guard !exceeds else { return nil }
        let end = duration > 0 ? min(duration, 86_400) : 86_400
        return min(end, max(0, Double(ms) / 1_000))
    }
}
