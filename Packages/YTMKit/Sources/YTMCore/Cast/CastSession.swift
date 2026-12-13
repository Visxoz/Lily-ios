import Foundation
import Network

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
    private static let refusals: Set<String> = ["LOAD_FAILED", "LOAD_CANCELLED", "INVALID_REQUEST", "INVALID_PLAYER_STATE"]
    private static let unreachable = YTMError(.network, String(localized: "Couldn't reach the Cast device."))
    private static let notLaunched = YTMError(.network, String(localized: "The Cast device didn't open its player."))

    private init(_ connection: NWConnection, rejoining: String?) {
        self.connection = connection
        self.rejoining = rejoining
        (updates, sink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
    }

    /// Only reached unclosed should its owner drop it, so the reading loop never outlives it
    deinit {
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
            while let message = await Self.read(connection) {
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
        send(CastMessage.Namespace.connection, ["type": "CONNECT"], to: CastMessage.receiver)
        let launch: [String: Any] = rejoining == nil ? ["type": "LAUNCH", "appId": Self.defaultMediaReceiver] : ["type": "GET_STATUS"]
        request(CastMessage.Namespace.receiver, launch, to: CastMessage.receiver)
        let timeout = Task { [weak self] in
            try await Task.sleep(for: Self.launchWait)
            await self?.failLaunch()
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { launched = $0 }
    }

    private func failLaunch() {
        launched?.resume(throwing: Self.notLaunched)
        launched = nil
    }

    // MARK: Commands

    /// Replaces the receiver's queue with `items`, the first starting at `position`, sounding only if `playing`
    public func load(_ items: [CastItem], from position: Double, playing: Bool) {
        guard let transport else { return }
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
        guard let request = media(["type": "QUEUE_GET_ITEM_IDS"]) else { return nil }
        let timeout = Task { [weak self] in
            try await Task.sleep(for: Self.replyWait)
            await self?.answer(request, nil)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { asked[request] = $0 }
    }

    public func setPlaying(_ playing: Bool) {
        wanted = media(["type": playing ? "PLAY" : "PAUSE"]) == nil ? playing : nil
    }

    public func seek(to position: Double) {
        seekWanted = media(["type": "SEEK", "currentTime": position]) == nil ? position : nil
    }

    public func setVolume(_ volume: CastVolume) {
        request(CastMessage.Namespace.receiver, ["type": "SET_VOLUME", "volume": ["level": volume.level, "muted": volume.muted]], to: CastMessage.receiver)
    }

    /// `stoppingApp` closes the player on the TV too, as when the user stops casting
    public func close(stoppingApp: Bool) {
        guard !closed else { return }
        closed = true
        if stoppingApp, let appSession {
            request(CastMessage.Namespace.receiver, ["type": "STOP", "sessionId": appSession], to: CastMessage.receiver)
        }
        if let transport { send(CastMessage.Namespace.connection, ["type": "CLOSE"], to: transport) }
        // Graceful, so what was just sent still goes
        connection.cancel()
        reading?.cancel()
        beating?.cancel()
        launched?.resume(throwing: Self.unreachable)
        launched = nil
        for done in asked.values { done.resume(returning: nil) }
        asked = [:]
        sink.finish()
    }

    // MARK: Wire

    /// The request's id, nil before the receiver has named its media session
    @discardableResult
    private func media(_ object: [String: Any]) -> Int? {
        guard let transport, let mediaSession else { return nil }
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

    /// Whether commands should name `status`'s media session: not the replaced one ending, though a receiver
    /// reusing its id for the new song says so by playing on under it
    static func adopts(_ status: CastMediaStatus, superseded: Int?) -> Bool {
        status.session != superseded || status.state != .idle
    }

    private func send(_ namespace: String, _ object: [String: Any], to destination: String) {
        let message = CastMessage(destination: destination, namespace: namespace, payload: CastMessage.json(object))
        connection.send(content: message.framed, completion: .idempotent)
    }

    /// False once the receiver has left a few pings unanswered, as a dropped Wi-Fi never says so
    private func beat() -> Bool {
        guard !closed, unanswered < Self.missedBeats else {
            close(stoppingApp: false)
            return false
        }
        send(CastMessage.Namespace.heartbeat, ["type": "PING"], to: CastMessage.receiver)
        unanswered += 1
        return true
    }

    private func handle(_ message: CastMessage) {
        unanswered = 0
        guard let object = message.object, let type = object["type"] as? String else { return }
        switch (message.namespace, type) {
        case (CastMessage.Namespace.heartbeat, "PING"):
            send(CastMessage.Namespace.heartbeat, ["type": "PONG"], to: message.source)
        case (CastMessage.Namespace.receiver, "RECEIVER_STATUS"):
            if let status = CastReceiverStatus(object) { receiverChanged(status) }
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
            close(stoppingApp: false)
        default:
            break
        }
    }

    private func receiverChanged(_ status: CastReceiverStatus) {
        if let volume = status.volume { sink.yield(.volume(volume)) }
        if let appSession {
            // Another sender took the device over, or someone closed the player on it
            if !status.apps.contains(where: { $0.session == appSession }) { close(stoppingApp: false) }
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

    /// The next text message, nil once the connection ends or sends something no receiver would
    private static func read(_ connection: NWConnection) async -> CastMessage? {
        while let header = await receive(4, on: connection), let length = CastMessage.length(ofHeader: header),
              let body = await receive(length, on: connection) {
            if let message = CastMessage(body: ArraySlice(body)) { return message }
        }
        return nil
    }

    private static func receive(_ count: Int, on connection: NWConnection) async -> Data? {
        await withCheckedContinuation { done in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                done.resume(returning: error == nil && data?.count == count ? data : nil)
            }
        }
    }
}
