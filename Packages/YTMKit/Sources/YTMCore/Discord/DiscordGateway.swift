import Foundation

enum DiscordGatewayEvent: Equatable, Sendable {
    case hello(intervalMs: Int)
    case heartbeatRequest
    case heartbeatAck
    case ready(seq: Int?, sessionID: String, resumeURL: String?)
    case resumed(seq: Int?)
    case dispatch(seq: Int?)
    case reconnect
    case invalidSession(resumable: Bool)
    case ignored
}

enum DiscordCloseAction: Equatable, Sendable {
    case authenticationFailed
    case fatal(String)
    case rateLimited
    case resumeImmediately
    case freshIdentify
    case backoff
}

struct DiscordResumeState: Equatable, Sendable {
    var sessionID: String
    var resumeURL: String?
    var sequence: Int
}

/// Gateway frames use custom encoding so null fields stay explicit for Discord's parser
enum DiscordGateway {
    static let defaultURL = URL(string: "wss://gateway.discord.gg/?v=10&encoding=json")
    static let ackGrace: Duration = .seconds(15)
    static let rateLimitCooldown: Duration = .seconds(60)
    static let minBackoff: Duration = .seconds(2)
    static let maxBackoff: Duration = .seconds(60)
    static let maxPreReadyFailures = 6

    private struct HelloData: Decodable {
        let heartbeatInterval: Int?

        private enum CodingKeys: String, CodingKey {
            case heartbeatInterval = "heartbeat_interval"
        }
    }

    private struct ReadyData: Decodable {
        let sessionID: String?
        let resumeURL: String?

        private enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case resumeURL = "resume_gateway_url"
        }
    }

    private enum GatewayData {
        case hello(Int)
        case ready(sessionID: String, resumeURL: String?)
        case resumable(Bool)
        case none
    }

    /// Decodes only the envelope fields Discord presence needs so large READY trees stay unallocated
    private struct GatewayEnvelope: Decodable {
        let op: Int
        let seq: Int?
        let type: String?
        let data: GatewayData

        private enum CodingKeys: String, CodingKey {
            case op
            case seq = "s"
            case type = "t"
            case data = "d"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            op = try container.decode(Int.self, forKey: .op)
            seq = try? container.decodeIfPresent(Int.self, forKey: .seq)
            type = try? container.decodeIfPresent(String.self, forKey: .type)
            switch op {
            case 10:
                if let hello = try? container.decodeIfPresent(HelloData.self, forKey: .data),
                   let interval = hello.heartbeatInterval, interval > 0
                {
                    data = .hello(interval)
                } else {
                    data = .none
                }
            case 0 where type == "READY":
                if let ready = try? container.decodeIfPresent(ReadyData.self, forKey: .data),
                   let sessionID = ready.sessionID, !sessionID.isEmpty
                {
                    data = .ready(sessionID: sessionID, resumeURL: ready.resumeURL)
                } else {
                    data = .none
                }
            case 9:
                data = .resumable((try? container.decodeIfPresent(Bool.self, forKey: .data)) ?? false)
            default:
                data = .none
            }
        }
    }

    private struct PresencePayload: Encodable {
        let activities: [DiscordActivity.WirePayload]
        let status: String
        let afk: Bool

        private enum CodingKeys: String, CodingKey {
            case since
            case activities
            case status
            case afk
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeNil(forKey: .since)
            try container.encode(activities, forKey: .activities)
            try container.encode(status, forKey: .status)
            try container.encode(afk, forKey: .afk)
        }
    }

    private struct PresenceFrame: Encodable {
        let op = 3
        let d: PresencePayload
    }

    private struct IdentifyPayload: Encodable {
        let token: String
        let intents = 0
        let compress = false
        let properties: DiscordFingerprint.Properties
        let presence: PresencePayload
    }

    private struct IdentifyFrame: Encodable {
        let op = 2
        let d: IdentifyPayload
    }

    private struct ResumePayload: Encodable {
        let token: String
        let sessionID: String
        let seq: Int

        private enum CodingKeys: String, CodingKey {
            case token
            case sessionID = "session_id"
            case seq
        }
    }

    private struct ResumeFrame: Encodable {
        let op = 6
        let d: ResumePayload
    }

    /// Keeps a broken or hostile resume URL from taking the socket off discord.gg
    static func gatewayURL(resumeURL: String?) -> URL? {
        guard let resumeURL else { return defaultURL }
        let trimmed = resumeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else { return defaultURL }
        if components.path.isEmpty {
            components.path = "/"
        }
        var items = components.queryItems ?? []
        setQueryItem(name: "v", value: "10", in: &items)
        setQueryItem(name: "encoding", value: "json", in: &items)
        components.queryItems = items
        guard let url = components.url, HTTP.isAllowedSocket(url) else { return defaultURL }
        return url
    }

    private static func setQueryItem(name: String, value: String, in items: inout [URLQueryItem]) {
        if let index = items.firstIndex(where: { $0.name == name }) {
            items[index].value = value
        } else {
            items.append(URLQueryItem(name: name, value: value))
        }
    }

    static func parse(_ message: DiscordSocketMessage, decoder: JSONDecoder = JSONDecoder()) -> DiscordGatewayEvent {
        if case .text(let text) = message,
           text == #"{"op":11}"# || text == #"{"t":null,"s":null,"op":11,"d":null}"#
        {
            return .heartbeatAck
        }
        let data: Data = switch message {
        case .text(let text): Data(text.utf8)
        case .data(let raw): raw
        }
        guard let envelope = try? decoder.decode(GatewayEnvelope.self, from: data) else { return .ignored }
        switch envelope.op {
        case 10:
            guard case .hello(let interval) = envelope.data else { return .ignored }
            return .hello(intervalMs: interval)
        case 1:
            return .heartbeatRequest
        case 11:
            return .heartbeatAck
        case 0:
            switch envelope.type {
            case "READY":
                guard case .ready(let sessionID, let resumeURL) = envelope.data else {
                    return .dispatch(seq: envelope.seq)
                }
                return .ready(seq: envelope.seq, sessionID: sessionID, resumeURL: resumeURL)
            case "RESUMED":
                return .resumed(seq: envelope.seq)
            default:
                return .dispatch(seq: envelope.seq)
            }
        case 7:
            return .reconnect
        case 9:
            guard case .resumable(let resumable) = envelope.data else { return .invalidSession(resumable: false) }
            return .invalidSession(resumable: resumable)
        default:
            return .ignored
        }
    }

    static func heartbeat(seq: Int?) -> String {
        seq.map { #"{"op":1,"d":\#($0)}"# } ?? #"{"op":1,"d":null}"#
    }

    static func identify(
        accessToken: String,
        status: DiscordStatus,
        activity: DiscordActivity?,
        fingerprint: DiscordFingerprint,
        encoder: JSONEncoder = JSONEncoder()
    ) -> String? {
        let presence = PresencePayload(
            activities: activity.map { [$0.wirePayload] } ?? [],
            status: status.rawValue,
            afk: false
        )
        return encode(
            IdentifyFrame(d: IdentifyPayload(token: "Bearer \(accessToken)", properties: fingerprint.properties, presence: presence)),
            using: encoder
        )
    }

    static func resume(
        accessToken: String, sessionID: String, seq: Int, encoder: JSONEncoder = JSONEncoder()
    ) -> String? {
        encode(ResumeFrame(d: ResumePayload(token: "Bearer \(accessToken)", sessionID: sessionID, seq: seq)), using: encoder)
    }

    static func presenceUpdate(
        status: DiscordStatus, activity: DiscordActivity?, encoder: JSONEncoder = JSONEncoder()
    ) -> String? {
        let presence = PresencePayload(
            activities: activity.map { [$0.wirePayload] } ?? [],
            status: status.rawValue,
            afk: false
        )
        return encode(PresenceFrame(d: presence), using: encoder)
    }

    static func closeAction(for code: Int) -> DiscordCloseAction {
        switch code {
        case 4004:
            .authenticationFailed
        case 4010...4014:
            .fatal(String(localized: "Discord refused the connection (\(code))."))
        case 4008:
            .rateLimited
        case 4000:
            .resumeImmediately
        case 4001, 4002, 4003, 4005, 4006, 4007, 4009:
            .freshIdentify
        default:
            .backoff
        }
    }

    static func backoff(attempt: Int, base: Duration = minBackoff, cap: Duration = maxBackoff) -> Duration {
        let shift = min(max(attempt, 0), 5)
        return min(base * (1 << shift), cap)
    }

    private static func encode(_ value: some Encodable, using encoder: JSONEncoder) -> String? {
        guard let data = try? encoder.encode(value) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
