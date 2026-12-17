import Foundation
import Network
import Synchronization

/// Cast V2 to one device's Default Media Receiver over TLS. `updates` ends when the session does, whoever ends it.
public actor CastSession {
    public enum Update: Sendable {
        case media(CastMediaStatus)
        case volume(CastVolume)
        /// The receiver refused the last load, or with `jump` the last jump, which a load can still play
        case failed(jump: Bool)
    }

    public nonisolated let updates: AsyncStream<Update>
    private let sink: AsyncStream<Update>.Continuation
    private let connection: NWConnection
    /// The player session to join rather than launching one
    private let rejoining: String?
    /// The receiver app's own end, its session to stop or rejoin it and the media session commands name
    private var transport: String?
    public private(set) var appSession: String?
    private var mediaSession: Int?
    /// The media session a load replaced, whose late word mustn't become the one commands name
    private var superseded: Int?
    private var requests = 0
    /// Only a refusal of the latest load or jump counts, earlier ones were replaced on purpose
    private var loadRequest: (id: Int, jump: Bool)?
    /// Play or pause asked while a load is on its way, sent once the receiver names the new media session
    private var wanted: Bool?
    /// A seek asked while a load is on its way, sent once the receiver names the new media session
    private var seekWanted: Double?
    private var asked: [Int: CheckedContinuation<[Int]?, Never>] = [:]
    /// Counted rather than timed, as a clock runs on while iOS suspends Lily
    private var unanswered = 0
    private var launched: CheckedContinuation<Void, any Error>?
    private var reading: Task<Void, Never>?
    private var beating: Task<Void, Never>?
    private var closed = false

    static let queue = DispatchQueue(label: "Lily.Cast")
    private static let defaultMediaReceiver = "CC1AD845"
    /// Receivers drop a sender after about 10 s without a ping
    private static let heartbeat = Duration.seconds(5)
    private static let missedBeats = 3
    private static let launchWait = Duration.seconds(20)
    private static let replyWait = Duration.seconds(3)
    private static let closeFlushWait = Duration.milliseconds(200)
    private static let refusals: Set<String> = ["LOAD_FAILED", "LOAD_CANCELLED", "INVALID_REQUEST", "INVALID_PLAYER_STATE"]
    private static let emptyObjectData = Data("{}".utf8)
    private static let closePayload = Data(#"{"type":"CLOSE"}"#.utf8)
    private static let unreachable = YTMError(.network, String(localized: "Couldn't reach the Cast device."))
    private static let notLaunched = YTMError(.network, String(localized: "The Cast device didn't open its player."))

    init(_ connection: NWConnection, rejoining: String?) {
        self.connection = connection
        self.rejoining = rejoining
        (updates, sink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
    }

    /// Only reached unclosed should its owner drop it, so the reading and heartbeat loops never outlive it
    isolated deinit {
        reading?.cancel()
        beating?.cancel()
        connection.cancel()
        sink.finish()
    }

    /// Connects and opens the Default Media Receiver, ready for `load`, or with `appSession` joins that one still
    /// running, throwing should it have gone
    public static func open(_ device: CastDevice, rejoining appSession: String? = nil) async throws -> CastSession {
        let tls = NWProtocolTLS.Options()
        // Cast devices present a self-signed certificate, trusted for this connection alone
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in complete(true) }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        // Control commands are small interactive frames, so skip Nagle buffering
        tcp.noDelay = true
        let connection = NWConnection(to: device.endpoint, using: NWParameters(tls: tls, tcp: tcp))
        guard await ready(connection) else {
            connection.cancel()
            throw unreachable
        }
        let session = CastSession(connection, rejoining: appSession)
        do {
            try await session.launch()
        } catch {
            // A failed rejoin leaves the player it looked for be
            await session.close(stoppingApp: appSession == nil)
            throw error
        }
        return session
    }

    private static func ready(_ connection: NWConnection) async -> Bool {
        let (states, changed) = AsyncStream.makeStream(of: NWConnection.State.self)
        defer { changed.finish() }
        connection.stateUpdateHandler = { changed.yield($0) }
        connection.start(queue: queue)
        // Ends early should the opening task be cancelled
        for await state in states {
            switch state {
            case .ready: return true
            case .waiting, .failed, .cancelled: return false
            default: continue
            }
        }
        return false
    }

    private func launch() async throws {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled: Task { await self.close(stoppingApp: false) }
            default: break
            }
        }
        reading = Task { [weak self, connection] in
            var reader = Reader()
            while let message = await reader.next(on: connection) {
                await self?.handle(message)
            }
            await self?.close(stoppingApp: false)
        }
        beating = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heartbeat, tolerance: .seconds(1))
                guard let self, await beat() else { return }
            }
        }
        connection.send(content: CastMessage.connectReceiverFrame, completion: .idempotent)
        let launch: [String: Any] = rejoining == nil ? ["type": "LAUNCH", "appId": Self.defaultMediaReceiver] : ["type": "GET_STATUS"]
        request(CastMessage.Namespace.receiver, launch, to: CastMessage.receiver)
        let timeout = Task { [weak self] in
            try await Task.sleep(for: Self.launchWait)
            await self?.failLaunch()
        }
        defer { timeout.cancel() }
        try await withTaskCancellationHandler {
            try await self.waitForLaunch()
        } onCancel: {
            Task { await self.failLaunch(CancellationError()) }
        }
    }

    private func waitForLaunch() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                launched = continuation
            }
        }
    }

    private func failLaunch(_ error: any Error = CastSession.notLaunched) {
        launched?.resume(throwing: error)
        launched = nil
    }

    // MARK: Commands

    /// Replaces the receiver's queue with `items`, the first starting at `position`, sounding only if `playing`
    public func load(_ items: [CastItem], from position: Double, playing: Bool) {
        guard !closed, let transport else { return }
        // Two loads before word of either keep the session both replaced
        superseded = mediaSession ?? superseded
        mediaSession = nil
        wanted = nil
        // The load carries its own start
        seekWanted = nil
        loadRequest = (request(CastMessage.Namespace.media, Self.queueLoad(items, from: position, playing: playing), to: transport), false)
    }

    static func queueLoad(_ items: [CastItem], from position: Double, playing: Bool) -> [String: Any] {
        // Only the first waits on the play state, the rest must play on as each ends
        let items = items.enumerated().map { $1.json(autoplay: playing || $0 > 0) }
        return ["type": "QUEUE_LOAD", "items": items, "startIndex": 0, "repeatMode": "REPEAT_OFF", "currentTime": position]
    }

    /// Adds to the end of the receiver's queue, false before it has said what it holds
    public func append(_ items: [CastItem]) -> Bool {
        media(["type": "QUEUE_INSERT", "items": items.map { $0.json() }]) != nil
    }

    /// Drops items the receiver holds, by its ids, false before it has said what it holds
    public func remove(_ items: [Int]) -> Bool {
        media(["type": "QUEUE_REMOVE", "itemIds": items]) != nil
    }

    /// Moves on to an item the receiver already holds, false before it has said what it holds
    public func jump(to item: Int, from position: Double) -> Bool {
        guard let request = media(["type": "QUEUE_UPDATE", "currentItemId": item, "currentTime": position]) else { return false }
        loadRequest = (request, true)
        return true
    }

    /// The receiver's item ids in its queue's order, nil should it not say
    public func itemIDs() async -> [Int]? {
        guard !closed, !Task.isCancelled, let request = media(["type": "QUEUE_GET_ITEM_IDS"]) else { return nil }
        let timeout = Task { [weak self] in
            try await Task.sleep(for: Self.replyWait)
            await self?.answer(request, nil)
        }
        defer { timeout.cancel() }
        return await withTaskCancellationHandler {
            await self.waitForItemIDs(request)
        } onCancel: {
            Task { await self.answer(request, nil) }
        }
    }

    private func waitForItemIDs(_ request: Int) async -> [Int]? {
        await withCheckedContinuation { (continuation: CheckedContinuation<[Int]?, Never>) in
            if closed || Task.isCancelled {
                continuation.resume(returning: nil)
            } else {
                asked[request] = continuation
            }
        }
    }

    public func setPlaying(_ playing: Bool) {
        wanted = media(["type": playing ? "PLAY" : "PAUSE"]) == nil ? playing : nil
    }

    public func seek(to position: Double) {
        seekWanted = media(["type": "SEEK", "currentTime": position]) == nil ? position : nil
    }

    public func setVolume(_ volume: CastVolume) {
        guard !closed else { return }
        request(CastMessage.Namespace.receiver, ["type": "SET_VOLUME", "volume": ["level": volume.level, "muted": volume.muted]], to: CastMessage.receiver)
    }

    /// `stoppingApp` closes the player on the TV too, as when the user stops casting
    public func close(stoppingApp: Bool) async {
        guard !closed else { return }
        closed = true
        reading?.cancel()
        beating?.cancel()
        launched?.resume(throwing: Self.unreachable)
        launched = nil
        for done in asked.values { done.resume(returning: nil) }
        asked = [:]
        sink.finish()
        var frames: [Data] = []
        if stoppingApp, let appSession {
            requests += 1
            frames.append(Self.encodeFrame(
                CastMessage.Namespace.receiver,
                ["type": "STOP", "sessionId": appSession, "requestId": requests],
                to: CastMessage.receiver
            ))
        }
        if let transport {
            frames.append(CastMessage.frame(
                destination: transport,
                namespace: CastMessage.Namespace.connection,
                payloadBytes: Self.closePayload
            ))
        }
        // Wait briefly for STOP and CLOSE to reach the wire before tearing down TLS
        if !frames.isEmpty {
            await Self.flushTeardown(frames, on: connection, timeout: Self.closeFlushWait, ignoreCancellation: stoppingApp)
        }
        connection.cancel()
    }

    /// Runs `send` and waits for its completion callback, bounding the wait so a dead link never hangs teardown
    static func waitForTeardown(
        timeout: Duration = closeFlushWait,
        ignoreCancellation: Bool = false,
        _ send: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void
    ) async -> Bool {
        final class Gate: Sendable {
            private struct State: Sendable {
                var result: Bool?
                var continuation: CheckedContinuation<Bool, Never>?
            }

            private let state = Mutex(State())

            var currentResult: Bool? { state.withLock(\.result) }

            func finish(completed: Bool) {
                let continuation = state.withLock { state -> CheckedContinuation<Bool, Never>? in
                    guard state.result == nil else { return nil }
                    state.result = completed
                    let cont = state.continuation
                    state.continuation = nil
                    return cont
                }
                continuation?.resume(returning: completed)
            }

            func wait() async -> Bool {
                await withCheckedContinuation { continuation in
                    let immediate = state.withLock { state -> Bool? in
                        if let result = state.result { return result }
                        state.continuation = continuation
                        return nil
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                    }
                }
            }
        }
        let gate = Gate()
        // Always enqueue teardown frames before checking cancellation so STOP and CLOSE still leave the queue
        send { gate.finish(completed: true) }
        if !ignoreCancellation, Task.isCancelled {
            gate.finish(completed: false)
        }
        if let immediate = gate.currentResult { return immediate }
        let timer = Task.detached {
            try? await Task.sleep(for: timeout)
            gate.finish(completed: false)
        }
        defer { timer.cancel() }
        if ignoreCancellation {
            return await gate.wait()
        }
        return await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            gate.finish(completed: false)
        }
    }

    private static func flushTeardown(_ frames: [Data], on connection: NWConnection, timeout: Duration, ignoreCancellation: Bool) async {
        _ = await waitForTeardown(timeout: timeout, ignoreCancellation: ignoreCancellation) { done in
            connection.batch {
                for (index, frame) in frames.enumerated() {
                    let isLast = index == frames.count - 1
                    connection.send(
                        content: frame,
                        completion: isLast ? .contentProcessed { _ in done() } : .idempotent
                    )
                }
            }
        }
    }

    // MARK: Wire

    /// The request's id, nil before the receiver has named its media session
    @discardableResult
    private func media(_ object: [String: Any]) -> Int? {
        guard !closed, let transport, let mediaSession else { return nil }
        var object = object
        object["mediaSessionId"] = mediaSession
        return request(CastMessage.Namespace.media, object, to: transport)
    }

    @discardableResult
    private func request(_ namespace: String, _ object: [String: Any], to destination: String) -> Int {
        requests += 1
        var object = object
        object["requestId"] = requests
        send(namespace, object, to: destination)
        return requests
    }

    private func answer(_ request: Int, _ ids: [Int]?) {
        asked.removeValue(forKey: request)?.resume(returning: ids)
    }

    /// The request a refusal answers, nil for any other message
    static func refusedRequest(in object: [String: Any]) -> Int? {
        guard let type = object["type"] as? String, refusals.contains(type) else { return nil }
        return object["requestId"] as? Int
    }

    /// Whether refused `request` was a jump, nil unless it's the latest load or jump
    static func refusedJump(_ request: Int, latest: (id: Int, jump: Bool)?) -> Bool? {
        latest.flatMap { $0.id == request ? $0.jump : nil }
    }

    /// Whether commands should name `status`'s media session, skipping the replaced one ending unless the receiver
    /// reused its id and is playing on under it
    static func adopts(_ status: CastMediaStatus, superseded: Int?) -> Bool {
        status.session != superseded || status.state != .idle
    }

    private static func encodeFrame(_ namespace: String, _ object: [String: Any], to destination: String) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: object)) ?? Self.emptyObjectData
        return CastMessage.frame(destination: destination, namespace: namespace, payloadBytes: payload)
    }

    private func send(_ namespace: String, _ object: [String: Any], to destination: String) {
        guard !closed else { return }
        connection.send(content: Self.encodeFrame(namespace, object, to: destination), completion: .idempotent)
    }

    /// False once the receiver has left a few pings unanswered, as a dropped Wi-Fi never says so
    private func beat() async -> Bool {
        guard !closed, unanswered < Self.missedBeats else {
            await close(stoppingApp: false)
            return false
        }
        connection.send(content: CastMessage.pingFrame, completion: .idempotent)
        unanswered += 1
        return true
    }

    func handle(_ message: CastMessage) async {
        guard !closed else { return }
        unanswered = 0
        // Fast-path heartbeat frames so the 5 s PONG skips JSONSerialization altogether
        if message.namespace == CastMessage.Namespace.heartbeat {
            if message.payload.contains(#""PONG""#) { return }
            if message.payload.contains(#""PING""#) {
                if message.source == CastMessage.receiver {
                    connection.send(content: CastMessage.pongReceiverFrame, completion: .idempotent)
                } else {
                    send(CastMessage.Namespace.heartbeat, ["type": "PONG"], to: message.source)
                }
                return
            }
        }
        guard let object = message.object, let type = object["type"] as? String else { return }
        switch (message.namespace, type) {
        case (CastMessage.Namespace.receiver, "RECEIVER_STATUS"):
            if let status = CastReceiverStatus(object) { await receiverChanged(status) }
        case (CastMessage.Namespace.receiver, "LAUNCH_ERROR"):
            failLaunch()
        case (CastMessage.Namespace.media, "MEDIA_STATUS"):
            guard let status = CastMediaStatus(object) else { return }
            if Self.adopts(status, superseded: superseded) {
                mediaSession = status.session
                superseded = nil
                if let wanted { setPlaying(wanted) }
                if let seekWanted { seek(to: seekWanted) }
            }
            sink.yield(.media(status))
        case (CastMessage.Namespace.media, "QUEUE_ITEM_IDS"):
            if let request = object["requestId"] as? Int { answer(request, object["itemIds"] as? [Int]) }
        case (CastMessage.Namespace.media, _):
            guard let request = Self.refusedRequest(in: object) else { return }
            answer(request, nil)
            if let jump = Self.refusedJump(request, latest: loadRequest) {
                loadRequest = nil
                sink.yield(.failed(jump: jump))
            }
        case (CastMessage.Namespace.connection, "CLOSE") where message.source == transport:
            await close(stoppingApp: false)
        default:
            break
        }
    }

    private func receiverChanged(_ status: CastReceiverStatus) async {
        if let volume = status.volume { sink.yield(.volume(volume)) }
        if let appSession {
            // Another sender took the device over, or someone closed the player on it
            if !status.apps.contains(where: { $0.session == appSession }) { await close(stoppingApp: false) }
        } else if let app = status.apps.first(where: { app in rejoining.map { app.session == $0 } ?? (app.id == Self.defaultMediaReceiver) }) {
            appSession = app.session
            transport = app.transport
            send(CastMessage.Namespace.connection, ["type": "CONNECT"], to: app.transport)
            // Its song and place, for the player rejoining to take up
            if rejoining != nil { request(CastMessage.Namespace.media, ["type": "GET_STATUS"], to: app.transport) }
            launched?.resume()
            launched = nil
        } else if rejoining != nil {
            // Closed or taken over while Lily was away
            failLaunch()
        }
    }

    /// Buffers socket chunks so header, body and back-to-back messages take one receive call instead of two per frame
    private struct Reader: Sendable {
        private var buffer: [UInt8] = []
        private var cursor = 0

        /// The next text message, nil once the connection ends or sends something no receiver would
        mutating func next(on connection: NWConnection) async -> CastMessage? {
            while await fill(atLeast: 4, on: connection) {
                guard let length = CastMessage.length(ofHeader: buffer[cursor..<(cursor + 4)]),
                      await fill(atLeast: 4 + length, on: connection)
                else { return nil }
                let bodyStart = cursor + 4
                let bodyEnd = bodyStart + length
                let message = CastMessage(body: buffer[bodyStart..<bodyEnd])
                cursor = bodyEnd
                compactIfNeeded()
                if let message { return message }
            }
            return nil
        }

        private mutating func fill(atLeast needed: Int, on connection: NWConnection) async -> Bool {
            while buffer.count - cursor < needed {
                if cursor > 0, cursor == buffer.count {
                    buffer.removeAll(keepingCapacity: true)
                    cursor = 0
                }
                guard let chunk = await Self.receiveChunk(on: connection) else { return false }
                buffer.append(contentsOf: chunk)
            }
            return true
        }

        private mutating func compactIfNeeded() {
            if cursor == buffer.count {
                buffer.removeAll(keepingCapacity: true)
                cursor = 0
            } else if cursor >= 4096, cursor * 2 >= buffer.count {
                buffer.removeFirst(cursor)
                cursor = 0
            }
        }

        private static func receiveChunk(on connection: NWConnection) async -> Data? {
            await withCheckedContinuation { done in
                connection.receive(minimumIncompleteLength: 1, maximumLength: CastMessage.maxLength + 4) { data, _, _, error in
                    done.resume(returning: error == nil && data?.isEmpty == false ? data : nil)
                }
            }
        }
    }
}
