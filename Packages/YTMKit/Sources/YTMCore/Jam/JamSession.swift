import CryptoKit
import Foundation
import Synchronization

public enum JamEvent: Equatable, Sendable {
    case hosting(JamInvite)
    case waiting
    case connected
    case reconnecting
    case knock(JamMember)
    case joined(JamMember)
    case away(UInt8)
    case left(UInt8)
    case locked(Bool)
    case hostAway
    case hostBack
    case message(JamMessage, from: UInt8)
    case closed(JamClose)
}

public actor JamSession {
    public nonisolated let updates: AsyncStream<JamEvent>
    public nonisolated var relayNowMs: Int64? {
        clock.withLock { $0.relayTime(at: JamClock.ticks) }
    }

    struct Guest: Sendable, JamSecret {
        let invite: JamInvite
        let name: String
        var cipher: JamCipher?
        var token: JamToken?
        var slot: UInt8?
        var authenticated = false
        var hostAway = false
        var recovery: Recovery?
        // Save the last frame for leaving
        var budget = JamBucket(burst: 9, everyMs: 2_000)
        var inbound = JamMinute(600)
        var failures = JamMinute(2)
    }

    enum Job {
        case reader
        case writer
        case ping
        case path
        case sample
        case open
        case timeout
        case reconnect
        case approval
        case resume
        case resync
        case lifetime
    }

    typealias Connect = @Sendable (Data) throws -> any JamTransport
    private let connect: Connect
    private let network: SocketNetworkWatcher?
    private let sink: AsyncStream<JamEvent>.Continuation
    private var socket: (any JamTransport)?
    private var awaitingPong = false
    private var online = false
    private var started = false
    private var finished = false
    private var attempts = 0
    private var deadlines: [Job: (at: ContinuousClock.Instant, reason: JamClose)] = [:]
    let clock = Mutex(JamClock())
    var jobs: [Job: Task<Void, Never>] = [:]
    var host: JamHost?
    var guest: Guest?
    var sequence = JamSequence()
    var outbox = JamOutbox()
    var removals = Set<UInt8>()
    var welcomed = false
    var established = false
    var samples = Set<Int64>()
    // One under the relay's 12, as a probe that travels faster than the last would end the Jam
    var timeBudget = JamBucket(burst: 11, everyMs: 15_000)
    var inbound = JamMinute(1_200)

    public init() {
        self.init(guest: nil, network: SocketNetworkWatcher(), connect: { try JamSocket(room: $0) })
    }

    public init(joining invite: JamInvite, name: String) {
        self.init(guest: Guest(invite: invite, name: name), network: SocketNetworkWatcher(), connect: { try JamSocket(room: $0) })
    }

    init(guest: Guest?, network: SocketNetworkWatcher? = nil, connect: @escaping Connect) {
        self.guest = guest
        self.network = network
        self.connect = connect
        (updates, sink) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(128))
    }

    isolated deinit {
        for job in jobs.values { job.cancel() }
        socket?.close()
        sink.finish()
    }

    public func start() {
        guard !started, !finished else { return }
        started = true
        if guest == nil { host = JamHost() }
        deadline(.lifetime, after: .seconds(43_200), reason: .expired)
        deadline(.timeout, after: .seconds(20), reason: .unavailable)
        guard let network else { return pathChanged(true) }
        let (paths, changes) = AsyncStream<SocketNetworkWatcher.PathUpdate>.makeStream(bufferingPolicy: .bufferingNewest(8))
        jobs[.path] = Task { [weak self] in
            for await update in paths {
                guard !Task.isCancelled else { return }
                await self?.pathChanged(update.satisfied, recovered: update.recovered, interfaceChanged: update.interfaceChanged)
            }
        }
        network.start { update in changes.yield(update) }
    }

    public func end() async {
        guard welcomed, let active = socket else { return finish(.ended) }
        let command: JamCommand = host == nil ? .leave : .end
        // Cancelling a pending read can close the socket before the relay sees our last message
        let reader = jobs.removeValue(forKey: .reader)
        let writer = jobs.removeValue(forKey: .writer)
        socket = nil
        finish(.ended)

        let timeout = Task {
            try await Task.sleep(for: .seconds(1))
            writer?.cancel()
            reader?.cancel()
            active.close()
        }
        defer {
            timeout.cancel()
            active.close()
        }
        await writer?.value
        do {
            try await active.send(command.data)
            // The relay closes its end once it's processed END or LEAVE
            await reader?.value
        } catch {
            reader?.cancel()
        }
    }

    func finish(_ reason: JamClose) {
        guard !finished else { return }
        finished = true
        network?.stop()
        disconnect()
        for job in jobs.values { job.cancel() }
        jobs.removeAll()
        deadlines.removeAll()
        host = nil
        guest = nil
        sink.yield(.closed(reason))
        sink.finish()
    }

    func emit(_ event: JamEvent) {
        guard !finished else { return }
        if case .dropped = sink.yield(event) { finish(.flooding) }
    }

    func deadline(_ job: Job, after delay: Duration, reason: JamClose) {
        guard jobs[job] == nil else { return }
        let end = ContinuousClock.now + delay
        deadlines[job] = (end, reason)
        jobs[job] = Task { [weak self] in
            try? await Task.sleep(until: end)
            guard !Task.isCancelled else { return }
            _ = await self?.expired()
        }
    }

    func cancelDeadline(_ job: Job) {
        deadlines[job] = nil
        jobs.removeValue(forKey: job)?.cancel()
    }

    // After suspension a socket callback can run before the timer gets its turn
    func expired(at now: ContinuousClock.Instant = .now) -> Bool {
        guard let first = deadlines.values.min(by: { $0.at < $1.at }), now >= first.at else { return false }
        finish(first.reason)
        return true
    }

    func pathChanged(_ satisfied: Bool, recovered: Bool = false, interfaceChanged: Bool = false) {
        guard started, !finished else { return }
        let didRecover = (!online || recovered) && satisfied
        online = satisfied
        guard satisfied else {
            if established { dropped(sequence.connection) }
            return
        }
        if welcomed, didRecover || interfaceChanged { sampleClock() }
        if socket == nil && jobs[.reconnect] == nil { open() }
    }

    private func open() {
        guard !finished, online, socket == nil, !expired() else { return }
        do {
            try sequence.reconnect()
            let command: JamCommand
            let room: Data
            if let host {
                room = host.invite.room
                command = .open(host.invite.hostKey, host.token)
            } else if let guest {
                room = guest.invite.room
                if let token = guest.token {
                    command = .resume(token)
                } else {
                    // A dropped knock must never send the old public key under a fresh slot
                    let own = Curve25519.KeyAgreement.PrivateKey()
                    let cipher = try JamCipher(invite: guest.invite, own: own)
                    let bytes = try JamMessage.knock(name: guest.name).encoded()
                    command = try .knock(own.publicKey.rawRepresentation, cipher.seal(bytes, sequence: &sequence))
                    self.guest?.cipher = cipher
                }
            } else { return }
            let socket = try connect(room)
            self.socket = socket
            let id = sequence.connection
            jobs[.open] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { await self?.dropped(id) }
            }
            jobs[.reader] = Task { [weak self] in
                do {
                    while !Task.isCancelled {
                        let bytes = try await socket.receive()
                        await self?.receive(bytes, on: id)
                    }
                } catch is YTMError {
                    await self?.malformed(id)
                } catch {
                    await self?.dropped(id)
                }
            }
            jobs[.ping] = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(50), tolerance: .seconds(4))
                    if !Task.isCancelled { await self?.keepAlive(on: id) }
                }
            }
            enqueue(command)
        } catch {
            finish(.unavailable)
        }
    }

    private func malformed(_ id: UInt32) {
        if active(id) { finish(.unavailable) }
    }

    func keepAlive(on id: UInt32) {
        guard active(id), let socket else { return }
        // The previous ping has had a full interval, don't pile up callbacks on a silent socket
        guard !awaitingPong else { return dropped(id) }
        awaitingPong = true
        socket.ping { [weak self] received in
            Task { await self?.pong(received, on: id) }
        }
    }

    private func pong(_ received: Bool, on id: UInt32) {
        guard active(id) else { return }
        guard received else { return dropped(id) }
        awaitingPong = false
    }

    func active(_ id: UInt32) -> Bool {
        !finished && socket != nil && id == sequence.connection && !expired()
    }

    func ready() {
        jobs.removeValue(forKey: .open)?.cancel()
        if !established { cancelDeadline(.timeout) }
        established = true
    }

    func awaitConnection() {
        deadline(.timeout, after: .seconds(300), reason: .hostGone)
    }

    func confirmed() {
        cancelDeadline(.timeout)
        jobs.removeValue(forKey: .resync)?.cancel()
        attempts = 0
    }

    private static let connectionJobs: [Job] = [.reader, .writer, .open, .ping, .sample, .resync]

    private func disconnect() {
        for job in Self.connectionJobs { jobs.removeValue(forKey: job)?.cancel() }
        socket?.close()
        socket = nil
        awaitingPong = false
        welcomed = false
        guest?.authenticated = false
        guest?.hostAway = false
        guest?.recovery = nil
        if !finished, let recipients = host?.recipients {
            for slot in recipients where host?.away(slot) == true { emit(.away(slot)) }
        }
        outbox.clear()
    }

    func dropped(_ id: UInt32) {
        guard active(id), !Task.isCancelled else { return }
        let notify = welcomed || (jobs[.timeout] == nil && jobs[.resume] == nil)
        disconnect()
        guard !finished else { return }
        guard established else { return finish(.unavailable) }
        if guest?.token != nil {
            // The relay keeps an approved guest's slot this long, as iOS suspends a paused phone
            cancelDeadline(.timeout)
            deadline(.resume, after: .seconds(3600), reason: .hostGone)
        } else {
            awaitConnection()
        }
        if notify { emit(.reconnecting) }
        guard !finished else { return }
        let wait = min(15, 1 << min(4, attempts)) * 1_000 + Int.random(in: 0...400)
        attempts += 1
        jobs[.reconnect] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(wait))
            if !Task.isCancelled { await self?.retry() }
        }
    }

    private func retry() {
        jobs[.reconnect] = nil
        open()
    }

    func enqueue(_ command: JamCommand) {
        guard socket != nil else { return }
        guard outbox.enqueue(command) else { return finish(.flooding) }
        write()
    }

    func write() {
        guard jobs[.writer] == nil, let socket else { return }
        let id = sequence.connection
        jobs[.writer] = Task { [weak self] in
            do {
                while !Task.isCancelled, let step = await self?.next(on: id) {
                    switch step {
                    case .send(let bytes): try await socket.send(bytes)
                    case .wait: try await Task.sleep(for: .milliseconds(500))
                    }
                }
            } catch {
                await self?.dropped(id)
            }
        }
    }

    private func next(on id: UInt32) -> JamOutbox.Step? {
        guard active(id) else { return nil }
        do {
            let step = try outbox.next(host: host, sequence: &sequence, at: JamClock.ticks)
            if step == nil { jobs[.writer] = nil }
            return step
        } catch {
            finish(.unavailable)
            return nil
        }
    }
}
