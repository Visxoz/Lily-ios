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

    /// Pre-encoded frames for the 5 s heartbeat and initial receiver connect, avoiding JSON and protobuf work
    static let pingFrame = CastMessage(destination: receiver, namespace: Namespace.heartbeat, payload: #"{"type":"PING"}"#).framed
    static let pongReceiverFrame = CastMessage(destination: receiver, namespace: Namespace.heartbeat, payload: #"{"type":"PONG"}"#).framed
    static let connectReceiverFrame = CastMessage(destination: receiver, namespace: Namespace.connection, payload: #"{"type":"CONNECT"}"#).framed

    /// Nil for a binary payload or bytes that aren't a CastMessage
    init?(body: ArraySlice<UInt8>) {
        var index = body.startIndex
        let end = body.endIndex
        var payloadType: UInt64?
        var sourceRange: Range<Int>?
        var destinationRange: Range<Int>?
        var namespaceRange: Range<Int>?
        var payloadRange: Range<Int>?
        while index < end {
            guard let key = Protobuf.varint(body, &index) else { return nil }
            let field = key >> 3
            switch key & 7 {
            case 0:
                guard let value = Protobuf.varint(body, &index) else { return nil }
                if field == 5, payloadType == nil { payloadType = value }
            case 1:
                guard end - index >= 8 else { return nil }
                index += 8
            case 5:
                guard end - index >= 4 else { return nil }
                index += 4
            case 2:
                guard let length = Protobuf.varint(body, &index), length <= UInt64(end - index) else { return nil }
                let start = index
                index += Int(length)
                switch field {
                case 2 where sourceRange == nil: sourceRange = start..<index
                case 3 where destinationRange == nil: destinationRange = start..<index
                case 4 where namespaceRange == nil: namespaceRange = start..<index
                case 6 where payloadRange == nil: payloadRange = start..<index
                default: break
                }
            default:
                return nil
            }
        }
        guard (payloadType ?? 0) == 0,
              let sourceRange, let destinationRange, let namespaceRange, let payloadRange
        else { return nil }
        source = String(decoding: body[sourceRange], as: UTF8.self)
        destination = String(decoding: body[destinationRange], as: UTF8.self)
        namespace = String(decoding: body[namespaceRange], as: UTF8.self)
        payload = String(decoding: body[payloadRange], as: UTF8.self)
    }

    /// The protobuf behind its big-endian length, written in one allocation as the socket carries it
    var framed: Data {
        var payload = payload
        return payload.withUTF8 { bytes in
            Self.frame(source: source, destination: destination, namespace: namespace, payloadBytes: bytes)
        }
    }

    /// Frames raw UTF-8 JSON bytes directly without an intermediate String copy
    static func frame(
        source: String = CastMessage.sender, destination: String, namespace: String, payloadBytes: some Collection<UInt8>
    ) -> Data {
        var source = source
        var destination = destination
        var namespace = namespace
        return source.withUTF8 { src in
            destination.withUTF8 { dst in
                namespace.withUTF8 { ns in
                    let payloadCount = payloadBytes.count
                    // protocol_version CASTV2_1_0 and payload_type STRING are both 0, but proto2 requires them sent
                    let bodyLength = 2
                        + 1 + varintSize(src.count) + src.count
                        + 1 + varintSize(dst.count) + dst.count
                        + 1 + varintSize(ns.count) + ns.count
                        + 2
                        + 1 + varintSize(payloadCount) + payloadCount
                    var framed = Data(count: 4 + bodyLength)
                    framed.withUnsafeMutableBytes { raw in
                        guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        let length = UInt32(bodyLength)
                        base[0] = UInt8(length >> 24)
                        base[1] = UInt8((length >> 16) & 0xff)
                        base[2] = UInt8((length >> 8) & 0xff)
                        base[3] = UInt8(length & 0xff)
                        var offset = 4
                        base[offset] = 0x08
                        base[offset + 1] = 0x00
                        offset += 2
                        writeField(tag: 0x12, src, into: base, at: &offset)
                        writeField(tag: 0x1A, dst, into: base, at: &offset)
                        writeField(tag: 0x22, ns, into: base, at: &offset)
                        base[offset] = 0x28
                        base[offset + 1] = 0x00
                        offset += 2
                        base[offset] = 0x32
                        offset += 1
                        writeVarint(payloadCount, into: base, at: &offset)
                        if payloadCount > 0 {
                            if let contiguous = payloadBytes as? any ContiguousBytes {
                                contiguous.withUnsafeBytes { rawPayload in
                                    if let ptr = rawPayload.baseAddress {
                                        memcpy(base.advanced(by: offset), ptr, payloadCount)
                                    }
                                }
                                offset += payloadCount
                            } else {
                                let copied = payloadBytes.withContiguousStorageIfAvailable { buf -> Bool in
                                    if let ptr = buf.baseAddress {
                                        memcpy(base.advanced(by: offset), ptr, payloadCount)
                                    }
                                    return true
                                }
                                if copied != true {
                                    for byte in payloadBytes {
                                        base[offset] = byte
                                        offset += 1
                                    }
                                } else {
                                    offset += payloadCount
                                }
                            }
                        }
                    }
                    return framed
                }
            }
        }
    }

    private static func varintSize(_ value: Int) -> Int {
        var remaining = UInt64(value)
        var size = 1
        while remaining >= 0x80 {
            remaining >>= 7
            size += 1
        }
        return size
    }

    private static func writeVarint(_ value: Int, into base: UnsafeMutablePointer<UInt8>, at offset: inout Int) {
        var remaining = UInt64(value)
        while remaining >= 0x80 {
            base[offset] = UInt8(remaining & 0x7f) | 0x80
            offset += 1
            remaining >>= 7
        }
        base[offset] = UInt8(remaining)
        offset += 1
    }

    private static func writeField(
        tag: UInt8, _ bytes: UnsafeBufferPointer<UInt8>, into base: UnsafeMutablePointer<UInt8>, at offset: inout Int
    ) {
        base[offset] = tag
        offset += 1
        writeVarint(bytes.count, into: base, at: &offset)
        if bytes.count > 0, let ptr = bytes.baseAddress {
            memcpy(base.advanced(by: offset), ptr, bytes.count)
            offset += bytes.count
        }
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
        // Within a day, as the screens turn it into an Int
        position = min(max((status["currentTime"] as? Double) ?? 0, 0), 86_400)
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
