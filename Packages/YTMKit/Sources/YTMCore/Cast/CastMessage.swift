import Foundation

/// One Cast V2 message. Every namespace Lily speaks carries JSON, so binary payloads aren't kept
struct CastMessage: Equatable, Sendable {
    var source = CastMessage.sender
    var destination: String
    var namespace: String
    var payload: String

    static let sender = "sender-0"
    static let receiver = "receiver-0"
    /// Receivers refuse anything bigger, so a header claiming more is broken or hostile
    static let maxLength = 64 * 1024

    enum Namespace {
        static let connection = "urn:x-cast:com.google.cast.tp.connection"
        static let heartbeat = "urn:x-cast:com.google.cast.tp.heartbeat"
        static let receiver = "urn:x-cast:com.google.cast.receiver"
        static let media = "urn:x-cast:com.google.cast.media"
    }

    init(source: String = CastMessage.sender, destination: String, namespace: String, payload: String) {
        self.source = source
        self.destination = destination
        self.namespace = namespace
        self.payload = payload
    }

    /// Nil for a binary payload or bytes that aren't a CastMessage
    init?(body: ArraySlice<UInt8>) {
        guard let fields = Protobuf.fields(of: body),
              (Protobuf.varint(5, in: fields) ?? 0) == 0,
              let source = Protobuf.bytes(2, in: fields),
              let destination = Protobuf.bytes(3, in: fields),
              let namespace = Protobuf.bytes(4, in: fields),
              let payload = Protobuf.bytes(6, in: fields)
        else { return nil }
        self.source = String(decoding: source, as: UTF8.self)
        self.destination = String(decoding: destination, as: UTF8.self)
        self.namespace = String(decoding: namespace, as: UTF8.self)
        self.payload = String(decoding: payload, as: UTF8.self)
    }

    /// The protobuf behind its big-endian length, as the socket carries it
    var framed: Data {
        // protocol_version CASTV2_1_0 and payload_type STRING are both 0, but proto2 requires them sent
        let body = Protobuf.field(1, Int64(0)) + Protobuf.field(2, Data(source.utf8)) + Protobuf.field(3, Data(destination.utf8))
            + Protobuf.field(4, Data(namespace.utf8)) + Protobuf.field(5, Int64(0)) + Protobuf.field(6, Data(payload.utf8))
        let length = UInt32(body.count)
        return Data([UInt8(length >> 24), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff)]) + body
    }

    /// The body's length from a 4-byte header, nil when empty or too long
    static func length(ofHeader header: some DataProtocol) -> Int? {
        guard header.count == 4 else { return nil }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        return (1...maxLength).contains(length) ? length : nil
    }

    /// The JSON payload for `object`, which only ever holds strings, numbers, bools, arrays and dictionaries
    static func json(_ object: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    var object: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any]
    }
}

/// What the Default Media Receiver says of the song it holds
public struct CastMediaStatus: Equatable, Sendable {
    public enum State: String, Sendable {
        case idle = "IDLE"
        case playing = "PLAYING"
        case paused = "PAUSED"
        case buffering = "BUFFERING"
    }

    public enum IdleReason: String, Sendable {
        case finished = "FINISHED"
        case error = "ERROR"
        case cancelled = "CANCELLED"
        case interrupted = "INTERRUPTED"
    }

    /// The receiver's media session, which every media command names
    let session: Int
    public let state: State
    public let idleReason: IdleReason?
    /// Seconds into the song
    public let position: Double
    /// The URL the song was loaded with, sent only when the item changes
    public let contentId: String?

    /// The first status, nil when the receiver holds no media
    init?(_ object: [String: Any]) {
        guard let status = (object["status"] as? [[String: Any]])?.first,
              let session = status["mediaSessionId"] as? Int,
              let state = (status["playerState"] as? String).flatMap(State.init)
        else { return nil }
        self.session = session
        self.state = state
        idleReason = (status["idleReason"] as? String).flatMap(IdleReason.init)
        position = (status["currentTime"] as? Double) ?? 0
        contentId = (status["media"] as? [String: Any])?["contentId"] as? String
    }
}

/// The Cast device's own volume, from 0 to 1
public struct CastVolume: Equatable, Sendable {
    public var level: Double
    public var muted: Bool
}

/// The receiver's apps and volume
struct CastReceiverStatus: Equatable, Sendable {
    struct App: Equatable, Sendable {
        let id: String
        let session: String
        let transport: String
    }

    let apps: [App]
    let volume: CastVolume?

    init?(_ object: [String: Any]) {
        guard let status = object["status"] as? [String: Any] else { return nil }
        apps = (status["applications"] as? [[String: Any]] ?? []).compactMap { app in
            guard let id = app["appId"] as? String, let session = app["sessionId"] as? String,
                  let transport = app["transportId"] as? String
            else { return nil }
            return App(id: id, session: session, transport: transport)
        }
        volume = (status["volume"] as? [String: Any]).flatMap { volume in
            (volume["level"] as? Double).map { CastVolume(level: $0, muted: volume["muted"] as? Bool ?? false) }
        }
    }
}
