import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct JamSessionTests {
    private final class Socket: JamTransport {
        let inbound = DiscordTestHarness.AsyncQueue<Data>()
        let sent = DiscordTestHarness.AsyncQueue<Data>()
        let closed = Mutex(false)
        let pings = Mutex(0)

        func send(_ bytes: Data) async throws { sent.push(bytes) }
        func receive() async throws -> Data { try await inbound.next() }
        func ping(_: @escaping @Sendable (Bool) -> Void) {
            pings.withLock { $0 += 1 }
        }

        func close() {
            closed.withLock { $0 = true }
            let error = URLError(.networkConnectionLost)
            inbound.finish(throwing: error)
            sent.finish(throwing: error)
        }

        func next() async throws -> Data {
            while true {
                let data = try await sent.next()
                if data.first != 0x30 { return data }
            }
        }

        func checkEnd(_ session: JamSession, command: UInt8) async throws {
            let reader = try #require(await session.jobs[.reader])
            let ending = Task { await session.end() }
            #expect(try await next() == Data([command]))
            await session.end()
            #expect(!reader.isCancelled)
            #expect(!closed.withLock { $0 })
            inbound.push(Data([0x89, 1]))
            inbound.finish(throwing: URLError(.networkConnectionLost))
            await ending.value
            #expect(closed.withLock { $0 })
        }
    }

    private func welcome(slot: UInt8) -> Data {
        let flags: UInt8 = slot == 0 ? 5 : 1
        return Data([0x81, slot]) + Data(count: 8) + Data(repeating: slot, count: 16) + Data([flags])
    }

    private func watchdog(_ session: JamSession, _ sockets: Socket...) -> Task<Void, any Error> {
        Task {
            try await Task.sleep(for: .seconds(6))
            Issue.record("Jam didn't finish in time")
            for socket in sockets { socket.close() }
            await session.end()
        }
    }

    @Test func liveHandshakeAndReplayRejection() async throws {
        let hostSocket = Socket()
        let guestSocket = Socket()
        let host = JamSession(guest: nil) { _ in hostSocket }
        let timeout = watchdog(host, hostSocket, guestSocket)
        defer { timeout.cancel() }
        var hostEvents = host.updates.makeAsyncIterator()
        await host.start()
        let open = try await hostSocket.next()
        #expect(open.first == 1 && open.count == 65)
        hostSocket.inbound.push(welcome(slot: 0))
        guard case .hosting(let invite) = await hostEvents.next() else {
            Issue.record("Host didn't start")
            return
        }
        #expect(host.relayNowMs != nil)
        #expect(await hostEvents.next() == .locked(false))
        let guest = JamSession(guest: .init(invite: invite, name: "Ada")) { _ in guestSocket }
        var guestEvents = guest.updates.makeAsyncIterator()
        await guest.start()
        let knock = try await guestSocket.next()
        #expect(knock.first == 2 && knock.count <= 256)
        let member = JamMember(slot: 1, name: "Ada")
        guestSocket.inbound.push(Data([0x82]))
        #expect(await guestEvents.next() == .waiting)
        hostSocket.inbound.push(Data([0x83, 1]) + knock.dropFirst())
        #expect(await hostEvents.next() == .knock(member))
        await host.approve(1)
        #expect(try await hostSocket.next() == Data([0x20, 1]))
        await guest.receive(welcome(slot: 1), on: 1)
        let trusted = await guest.guest?.authenticated
        #expect(trusted == false)
        hostSocket.inbound.push(Data([0x84, 1]) + knock.dropFirst().prefix(32))
        #expect(await hostEvents.next() == .joined(member))
        let members = [JamMember(slot: 0, name: "Host"), member]
        await host.send(.roster(members: members, permissions: .add))
        let sealed = try await hostSocket.next()
        #expect(sealed.prefix(2) == Data([0x10, 1]))
        guestSocket.inbound.push(Data([0x91]) + sealed.dropFirst(2))
        #expect(await guestEvents.next() == .connected)
        #expect(await guestEvents.next() == .message(.roster(members: members, permissions: .add, recipient: 1), from: 0))
        let request = JamMessage.request(entryID: 1, action: .next)
        await guest.send(request)
        let outgoing = try await guestSocket.next()
        #expect(outgoing.first == 0x11)
        let forwarded = Data([0x90, 1]) + outgoing.dropFirst()
        hostSocket.inbound.push(forwarded)
        #expect(await hostEvents.next() == .message(request, from: 1))
        for _ in 0..<3 { hostSocket.inbound.push(forwarded) }
        #expect(await hostEvents.next() == .left(1))
        #expect(try await hostSocket.next() == Data([0x22, 1]))
        guestSocket.inbound.push(Data([0x89, 4]))
        #expect(await guestEvents.next() == .closed(.removed))
        try await hostSocket.checkEnd(host, command: 0x24)
        #expect(await hostEvents.next() == .closed(.ended))
        #expect(await hostEvents.next() == nil)
    }

    private func admit(_ knock: Data, to host: inout JamHost) {
        let key = Data(knock.dropFirst().prefix(32))
        _ = host.knock(slot: 1, guestKey: key, sealed: Data(knock.dropFirst(33)))
        _ = host.approve(1)
        _ = host.joined(1, guestKey: key)
    }

    @Test func conflictingWelcomeCannotPickAnotherGuestsBadge() async throws {
        let socket = Socket()
        var host = JamHost()
        let guest = JamSession(guest: .init(invite: host.invite, name: "Guest")) { _ in socket }
        let timeout = watchdog(guest, socket)
        defer { timeout.cancel() }
        var events = guest.updates.makeAsyncIterator()
        await guest.start()
        admit(try await socket.next(), to: &host)
        await guest.receive(welcome(slot: 2), on: 1)
        let members = [UInt8(0), 1, 2].map { JamMember(slot: $0, name: "Guest") }
        let roster = JamMessage.roster(members: members, permissions: [], recipient: 1)
        var sequence = JamSequence()
        try sequence.reconnect()
        let sealed = try host.seal(roster.encoded(), to: 1, sequence: &sequence)
        await guest.receive(Data([0x91]) + (try #require(sealed)), on: 1)
        #expect(await events.next() == .closed(.unavailable))
        #expect(await events.next() == nil)
    }

    @Test(arguments: [true, false])
    func guestClosesOnThirdBadTagOrPayload601(_ badTags: Bool) async throws {
        var host = JamHost()
        let (guest, socket, second) = reconnecting(.init(invite: host.invite, name: "Guest"))
        let timeout = watchdog(guest, socket, second)
        defer { timeout.cancel() }
        var events = guest.updates.makeAsyncIterator()
        await guest.start()
        admit(try await socket.next(), to: &host)
        await guest.receive(welcome(slot: 1), on: 1)
        let members = [JamMember(slot: 0, name: "Host"), JamMember(slot: 1, name: "Guest")]
        let roster = JamMessage.roster(members: members, permissions: [], recipient: 1)
        let plain = try roster.encoded()
        var sequence = JamSequence()
        try sequence.reconnect()

        // Drain every good message so the smaller event buffer can't trigger the flood check.
        let limit = badTags ? 4 : 601
        for index in 1...limit {
            let sealed = try host.seal(plain, to: 1, sequence: &sequence)
            var frame = Data([0x91]) + (try #require(sealed))
            let corrupt = badTags && index > 1
            if corrupt { frame[frame.count - 1] ^= 1 }
            if index == limit {
                socket.close()
                #expect(await events.next() == .reconnecting)
                #expect(try await second.next().first == 3)
                await guest.receive(welcome(slot: 1), on: 2)
                await guest.receive(frame, on: 2)
            } else {
                await guest.receive(frame, on: 1)
            }
            if index == 1 { #expect(await events.next() == .connected) }
            if index < limit {
                #expect(!socket.closed.withLock { $0 })
                if !corrupt { try #require(await events.next() == .message(roster, from: 0)) }
            }
        }
        #expect(await events.next() == .closed(badTags ? .unavailable : .flooding))
        #expect(await events.next() == nil)
        #expect(second.closed.withLock { $0 })
    }

    enum Outage: CaseIterable { case host, replacement, guest }

    @Test(arguments: Outage.allCases)
    func recoveryRequiresANewSealedSnapshot(_ outage: Outage) async throws {
        let hostDropped = outage != .guest
        var host = JamHost()
        let (guest, first, second) = reconnecting(.init(invite: host.invite, name: "Guest"))
        let timeout = watchdog(guest, first, second)
        defer { timeout.cancel() }
        var events = guest.updates.makeAsyncIterator()
        await guest.start()
        admit(try await first.next(), to: &host)
        await guest.receive(welcome(slot: 1), on: 1)
        var sequence = JamSequence()
        try sequence.reconnect()
        func sealed(_ message: JamMessage) throws -> Data {
            let payload = try host.seal(message.encoded(), to: 1, sequence: &sequence)
            return Data([0x91]) + (try #require(payload))
        }
        let members = [JamMember(slot: 0, name: "Host"), JamMember(slot: 1, name: "Guest")]
        let roster = JamMessage.roster(members: members, permissions: .add, recipient: 1)
        let original = try sealed(roster)
        await guest.receive(original, on: 1)
        #expect(await events.next() == .connected)
        #expect(await events.next() == .message(roster, from: 0))
        let lifetime = try #require(await guest.jobs[.lifetime])
        let connection: UInt32 = hostDropped ? 1 : 2
        let delayed = try sealed(roster)
        if hostDropped {
            if outage == .host {
                await guest.receive(Data([0x87]), on: 1)
                for _ in 0..<3 { await guest.receive(original, on: 1) }
            }
            try sequence.reconnect()
            await guest.receive(Data([0x88]), on: 1)
            #expect(await events.next() == .hostAway)
        } else {
            await guest.pathChanged(false)
            #expect(await events.next() == .reconnecting)
            #expect(first.closed.withLock { $0 })
            let retry = try #require(await guest.jobs[.reconnect])
            await retry.value
            #expect(await guest.sequence.connection == 1)
            await guest.pathChanged(true)
            #expect(try await second.next().first == 3)
            await guest.receive(welcome(slot: 1), on: 2)
            await guest.receive(Data([0x89, 1]), on: 1)
        }
        let socket = hostDropped ? first : second
        let resync = try await socket.next()
        let request = try host.request(Data(resync.dropFirst()), from: 1, now: 0)
        #expect(request == .request(entryID: 0, action: .resync))
        let deadline = try #require(await guest.jobs[.timeout])
        #expect(await guest.jobs[.resume] == nil)
        // The host may refuse this one, so another is always on its way
        let again = try #require(await guest.jobs[.resync])
        await guest.receive(original, on: connection)
        if hostDropped {
            await guest.receive(delayed, on: connection)
            #expect(await guest.guest?.recovery?.roster == nil)
        }
        await guest.receive(try sealed(.refused(.limit)), on: connection)
        await guest.receive(try sealed(roster), on: connection)
        let queue = JamMessage.queue(rev: 7, entries: [])
        await guest.receive(try sealed(queue), on: connection)
        let wrong = JamState(queueRev: 6, entryID: 0, positionMs: 0, atRelayMs: 0, playing: false)
        let invalid = JamState(queueRev: 7, entryID: 0, positionMs: 0, atRelayMs: .max, playing: false)
        await guest.receive(try sealed(.state(wrong)), on: connection)
        await guest.receive(try sealed(.state(invalid)), on: connection)
        #expect(await guest.guest?.authenticated == false)
        #expect(!deadline.isCancelled && !again.isCancelled)
        let state = JamMessage.state(JamState(queueRev: 7, entryID: 0, positionMs: 0, atRelayMs: 0, playing: false))
        await guest.receive(try sealed(state), on: connection)
        #expect(await events.next() == (hostDropped ? .hostBack : .connected))
        for message in [roster, queue, state] { #expect(await events.next() == .message(message, from: 0)) }
        #expect(deadline.isCancelled && again.isCancelled && !lifetime.isCancelled)
        await guest.receive(Data([0x89, 1]), on: connection)
        #expect(lifetime.isCancelled)
    }

    @Test(arguments: [true, false])
    func anOfflineGuestRetriesForLongerThanAnOnlineOneWaitsForTheHost(_ offline: Bool) async throws {
        let socket = Socket()
        var host = JamHost()
        let guest = JamSession(guest: .init(invite: host.invite, name: "Guest")) { _ in socket }
        let timeout = watchdog(guest, socket)
        defer { timeout.cancel() }
        var events = guest.updates.makeAsyncIterator()
        await guest.start()
        admit(try await socket.next(), to: &host)
        let before = ContinuousClock.now
        await guest.receive(welcome(slot: 1), on: 1)
        if offline {
            await guest.pathChanged(false)
            #expect(await events.next() == .reconnecting)
        } else {
            await guest.receive(Data([0x87]), on: 1)
            #expect(await events.next() == .hostAway)
            await guest.receive(Data([0x88]), on: 1)
        }
        let lifetime: Duration = .seconds(offline ? 3600 : 300)
        let early = await guest.expired(at: before + lifetime - .seconds(1))
        #expect(!early)
        let late = await guest.expired(at: .now + lifetime)
        #expect(late)
        #expect(await events.next() == .closed(.hostGone))
        #expect(await guest.jobs.isEmpty)
    }

    @Test(arguments: [true, false])
    func aDenialAfterJoiningIsATimeoutNotTheHostsRefusal(_ joined: Bool) async throws {
        let socket = Socket()
        var host = JamHost()
        let guest = JamSession(guest: .init(invite: host.invite, name: "Guest")) { _ in socket }
        let timeout = watchdog(guest, socket)
        defer { timeout.cancel() }
        var events = guest.updates.makeAsyncIterator()
        await guest.start()
        admit(try await socket.next(), to: &host)
        if joined { await guest.receive(welcome(slot: 1), on: 1) }
        await guest.receive(Data([0x89, JamClose.denied.rawValue]), on: 1)
        #expect(await events.next() == .closed(joined ? .expired : .denied))
    }

    @Test func unansweredPingStartsOneReconnect() async throws {
        let socket = Socket()
        let host = JamSession(guest: nil) { _ in socket }
        let timeout = watchdog(host, socket)
        defer { timeout.cancel() }
        var events = host.updates.makeAsyncIterator()
        await host.start()
        await host.receive(welcome(slot: 0), on: 1)
        _ = await events.next()
        _ = await events.next()
        await host.keepAlive(on: 1)
        #expect(!socket.closed.withLock { $0 })
        await host.keepAlive(on: 1)
        #expect(await events.next() == .reconnecting)
        #expect(socket.closed.withLock { $0 })
        #expect(socket.pings.withLock { $0 } == 1)
        await host.end()
        #expect(await host.jobs.isEmpty)
    }

    @Test func endingClosesASilentRelay() async throws {
        let socket = Socket()
        let host = JamSession(guest: nil) { _ in socket }
        let timeout = watchdog(host, socket)
        defer { timeout.cancel() }
        var events = host.updates.makeAsyncIterator()
        await host.start()
        socket.inbound.push(welcome(slot: 0))
        guard case .hosting = await events.next() else {
            Issue.record("Host didn't start")
            return
        }
        await host.end()
        #expect(socket.closed.withLock { $0 })
        #expect(await host.jobs.isEmpty)
    }

    private func reconnecting(_ guest: JamSession.Guest?) -> (JamSession, Socket, Socket) {
        let first = Socket()
        let second = Socket()
        let attempt = Mutex(0)
        let session = JamSession(guest: guest) { _ in
            attempt.withLock { value in
                value += 1
                return value == 1 ? first : second
            }
        }
        return (session, first, second)
    }

    @Test(arguments: [true, false], [JamClose.full, .flooding])
    func aBusyRelayDoesntEndAJamForAReturningPhone(_ hosting: Bool, _ reason: JamClose) async throws {
        let (session, first, second) = reconnecting(hosting ? nil : .init(invite: JamHost().invite, name: "Guest"))
        let timeout = watchdog(session, first, second)
        defer { timeout.cancel() }
        var events = session.updates.makeAsyncIterator()
        await session.start()
        await session.receive(welcome(slot: hosting ? 0 : 1), on: 1)
        if hosting {
            _ = await events.next()
            _ = await events.next()
        }
        first.close()
        #expect(await events.next() == .reconnecting)
        #expect(try await second.next().first == (hosting ? 1 : 3))
        await session.receive(Data([0x89, reason.rawValue]), on: 2)
        #expect(await session.jobs[.reconnect] != nil)
        await session.end()
        #expect(await events.next() == .closed(.ended))
    }

    @Test func aFullJamStillTurnsAwayAGuestWaitingToBeLetIn() async throws {
        let socket = Socket()
        let guest = JamSession(guest: .init(invite: JamHost().invite, name: "Guest")) { _ in socket }
        let timeout = watchdog(guest, socket)
        defer { timeout.cancel() }
        var events = guest.updates.makeAsyncIterator()
        await guest.start()
        await guest.receive(Data([0x82]), on: 1)
        #expect(await events.next() == .waiting)
        await guest.receive(Data([0x89, JamClose.full.rawValue]), on: 1)
        #expect(await events.next() == .closed(.full))
    }

    @Test func returningHostDropsSlotsMissingFromTheReplay() async throws {
        let (host, first, second) = reconnecting(nil)
        let timeout = watchdog(host, first, second)
        defer { timeout.cancel() }
        var events = host.updates.makeAsyncIterator()
        await host.start()
        await host.receive(welcome(slot: 0), on: 1)
        guard case .hosting(let invite) = await events.next() else {
            Issue.record("Host didn't start")
            return
        }
        _ = await events.next()
        var knocks: [Data] = []
        for slot in UInt8(1)...2 {
            let socket = Socket()
            let guest = JamSession(guest: .init(invite: invite, name: "Guest")) { _ in socket }
            await guest.start()
            let knock = try await socket.next()
            knocks.append(Data([0x83, slot]) + knock.dropFirst())
            await host.receive(knocks[knocks.count - 1], on: 1)
            #expect(await events.next() == .knock(JamMember(slot: slot, name: "Guest")))
            await host.approve(slot)
            await guest.end()
        }
        first.close()
        #expect(await events.next() == .reconnecting)
        #expect(try await second.next().first == 1)
        await host.receive(welcome(slot: 0).dropLast() + Data([1]), on: 2)
        #expect(await events.next() == .hosting(invite))
        #expect(await events.next() == .locked(false))
        await host.receive(Data([0x85, 1]), on: 2)
        #expect(await events.next() == .away(1))
        let probe = try await second.sent.next()
        #expect(probe.first == 0x30)
        await host.receive(Data([0x92]) + probe.dropFirst() + Data(count: 8), on: 2)
        #expect(await events.next() == .left(2))
        #expect(await host.host?.missing.isEmpty == true)
        // The relay never got the approval, so it goes again instead of turning them away
        await host.receive(knocks[0], on: 2)
        #expect(try await second.next() == Data([0x20, 1]))
        await host.receive(Data([0x89, 1]), on: 2)
    }

    @Test func returningHostEndsWhenRelayCreatedANewRoom() async throws {
        let (host, first, second) = reconnecting(nil)
        let timeout = watchdog(host, first, second)
        defer { timeout.cancel() }
        var events = host.updates.makeAsyncIterator()
        await host.start()
        #expect(try await first.next().first == 1)
        first.inbound.push(welcome(slot: 0))
        guard case .hosting = await events.next() else {
            Issue.record("Host didn't start")
            return
        }
        #expect(await events.next() == .locked(false))
        first.close()
        #expect(await events.next() == .reconnecting)
        #expect(try await second.next().first == 1)
        second.inbound.push(welcome(slot: 0))
        #expect(await events.next() == .closed(.hostGone))
        #expect(await events.next() == nil)
        #expect(second.closed.withLock { $0 })
    }

    @Test(arguments: [true, false])
    func onlyApprovedGuestsResume(_ approved: Bool) async throws {
        var host = JamHost()
        let (session, first, second) = reconnecting(.init(invite: host.invite, name: "Guest"))
        let timeout = watchdog(session, first, second)
        defer { timeout.cancel() }
        await session.start()
        var events = session.updates.makeAsyncIterator()
        let knock = try await first.next()
        first.inbound.push(Data([0x82]))
        #expect(await events.next() == .waiting)
        let approval = try #require(await session.jobs[.approval])
        if approved {
            admit(knock, to: &host)
            await session.receive(welcome(slot: 1), on: 1)
        }
        first.close()
        let retry = try await second.next()
        if approved {
            #expect(approval.isCancelled)
            #expect(retry == Data([3]) + Data(repeating: 1, count: 16))
            second.inbound.push(welcome(slot: 1))
            let resync = try await second.next()
            #expect(resync.prefix(5) == Data([0x11, 0, 0, 0, 2]))
            let request = try host.request(Data(resync.dropFirst()), from: 1, now: 0)
            #expect(request == .request(entryID: 0, action: .resync))
            try await second.checkEnd(session, command: 0x31)
        } else {
            #expect(retry.first == 2)
            #expect(knock.dropFirst().prefix(32) != retry.dropFirst().prefix(32))
            await session.receive(Data([0x82]), on: 2)
            #expect(await session.jobs[.approval] == approval)
            await session.end()
            #expect(approval.isCancelled)
        }
    }

    @Test func clockProbesStayUnderTheRelaysLimitOfTwelve() async {
        let socket = Socket()
        var budget = await JamSession(guest: nil) { _ in socket }.timeBudget
        var sent = 0
        while budget.take(at: 0) { sent += 1 }
        #expect(sent == 11)
    }

    @Test func pathChangedOnlyResamplesClockOnRecoveryOrInterfaceSwitch() async throws {
        let socket = Socket()
        let host = JamSession(guest: nil) { _ in socket }
        let timeout = watchdog(host, socket)
        defer { timeout.cancel() }
        var events = host.updates.makeAsyncIterator()
        await host.start()
        _ = try await socket.next()
        socket.inbound.push(welcome(slot: 0))
        _ = await events.next()
        _ = await events.next()

        // Cancel the initial welcome clock sample so we only observe what pathChanged triggers
        await host.jobs[.sample]?.cancel()
        // Same satisfied interface churn must not spawn a new clock sampling burst
        let before = await host.jobs[.sample]
        await host.pathChanged(true, interfaceChanged: false)
        #expect(await host.jobs[.sample] == before, "duplicate satisfied path skips sampleClock")

        // Switching interface (e.g. Wi-Fi <-> cellular or VPN toggle) starts a fresh sampleClock burst
        await host.pathChanged(true, interfaceChanged: true)
        let resampled = await host.jobs[.sample]
        #expect(resampled != nil && resampled != before, "interface switch triggers sampleClock")

        // Forwarded recovery flag still resamples even if online remained true
        await host.pathChanged(true, recovered: true, interfaceChanged: false)
        let afterRecovery = await host.jobs[.sample]
        #expect(afterRecovery != nil && afterRecovery != resampled, "recovered flag triggers sampleClock even while online")
        await host.end()
    }

    @Test func socketNetworkWatcherDetectsVPNTogglesAndDropRecovery() {
        var tracker = SocketNetworkWatcher.TransitionState()
        let wifi = SocketNetworkWatcher.InterfaceSignature(mask: SocketNetworkWatcher.InterfaceSignature.wifi, primary: "en0")
        let wifiVPN = SocketNetworkWatcher.InterfaceSignature(
            mask: SocketNetworkWatcher.InterfaceSignature.wifi | SocketNetworkWatcher.InterfaceSignature.other,
            primary: "utun3"
        )
        let wifiVPN2 = SocketNetworkWatcher.InterfaceSignature(
            mask: SocketNetworkWatcher.InterfaceSignature.wifi | SocketNetworkWatcher.InterfaceSignature.other,
            primary: "utun4"
        )
        let cellular = SocketNetworkWatcher.InterfaceSignature(mask: SocketNetworkWatcher.InterfaceSignature.cellular, primary: "pdp_ip0")

        // First satisfied path establishes baseline without reporting recovery or interface change
        #expect(tracker.advance(satisfied: true, signature: wifi) == .init(satisfied: true, recovered: false, interfaceChanged: false))
        // Identical path churn (DNS/IPv6 refresh) is ignored
        #expect(tracker.advance(satisfied: true, signature: wifi) == nil)
        // Turning a VPN on over Wi-Fi flips the `.other` bit and is flagged as an interface switch
        #expect(tracker.advance(satisfied: true, signature: wifiVPN) == .init(satisfied: true, recovered: false, interfaceChanged: true))
        // Switching tunnel interface name over the same bearer mask is also detected
        #expect(tracker.advance(satisfied: true, signature: wifiVPN2) == .init(satisfied: true, recovered: false, interfaceChanged: true))
        // Turning the VPN back off reports an interface switch
        #expect(tracker.advance(satisfied: true, signature: wifi) == .init(satisfied: true, recovered: false, interfaceChanged: true))
        // Dropping offline then returning on cellular reports recovery
        #expect(tracker.advance(satisfied: false, signature: nil) == .init(satisfied: false, recovered: false, interfaceChanged: false))
        #expect(tracker.advance(satisfied: true, signature: cellular) == .init(satisfied: true, recovered: true, interfaceChanged: false))
    }
}
