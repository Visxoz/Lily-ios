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
}

/// Gateway frames match Discord Social SDK's v10 schema
enum DiscordGateway {
    static let defaultURL = URL(string: "wss://gateway.discord.gg/?v=10&encoding=json")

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

    /// Decodes only the envelope fields Discord presence needs so large READY trees stay unallocated
    private struct GatewayEnvelope: Decodable {
        let event: DiscordGatewayEvent

        private enum CodingKeys: String, CodingKey {
            case op
            case seq = "s"
            case type = "t"
            case data = "d"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let op = try container.decode(Int.self, forKey: .op)
            switch op {
            case 0:
                let seq = try? container.decodeIfPresent(Int.self, forKey: .seq)
                let type = try? container.decodeIfPresent(String.self, forKey: .type)
                if type == "READY",
                   let ready = try? container.decodeIfPresent(ReadyData.self, forKey: .data),
                   let sessionID = ready.sessionID, !sessionID.isEmpty
                {
                    event = .ready(seq: seq, sessionID: sessionID, resumeURL: ready.resumeURL)
                } else {
                    event = type == "RESUMED" ? .resumed(seq: seq) : .dispatch(seq: seq)
                }
            case 1:
                event = .heartbeatRequest
            case 7:
                event = .reconnect
            case 9:
                event = .invalidSession(resumable: (try? container.decodeIfPresent(Bool.self, forKey: .data)) ?? false)
            case 10:
                if let hello = try? container.decodeIfPresent(HelloData.self, forKey: .data),
                   let interval = hello.heartbeatInterval, interval > 0
                {
                    event = .hello(intervalMs: interval)
                } else {
                    event = .ignored
                }
            case 11:
                event = .heartbeatAck
            default:
                event = .ignored
            }
        }
    }

    private struct PresencePayload: Encodable {
        let since = 0
        let activities: [DiscordActivity.WirePayload]
        let status: String
        let afk = false
    }

    private struct PresenceFrame: Encodable {
        let op = 3
        let d: PresencePayload
    }

    /// Discord asks clients to name their own library here
    private struct IdentifyProperties: Encodable {
        let os = "iOS"
        let browser = DiscordActivity.defaultName
        let device = DiscordActivity.defaultName
    }

    private struct IdentifyPayload: Encodable {
        let token: String
        let intents = 0
        let compress = false
        let properties: IdentifyProperties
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
        let data: Data = switch message {
        case .text(let text): Data(text.utf8)
        case .data(let raw): raw
        }
        return (try? decoder.decode(GatewayEnvelope.self, from: data))?.event ?? .ignored
    }

    static func heartbeat(seq: Int?) -> String {
        seq.map { #"{"op":1,"d":\#($0)}"# } ?? #"{"op":1,"d":null}"#
    }

    static func identify(accessToken: String, encoder: JSONEncoder = JSONEncoder()) -> String? {
        encode(
            IdentifyFrame(d: IdentifyPayload(token: "Bearer \(accessToken)", properties: IdentifyProperties())),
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
            status: status.rawValue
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
        // Discord invalidates sessions on 1000 and 1001, so skip a doomed resume round-trip
        case 1000, 1001, 4001, 4002, 4003, 4005, 4006, 4007, 4009:
            .freshIdentify
        default:
            .backoff
        }
    }

    static func backoff(attempt: Int, base: Duration, cap: Duration) -> Duration {
        let shift = min(max(attempt, 0), 5)
        return min(base * (1 << shift), cap)
    }

    private static func encode(_ value: some Encodable, using encoder: JSONEncoder) -> String? {
        guard let data = try? encoder.encode(value) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
