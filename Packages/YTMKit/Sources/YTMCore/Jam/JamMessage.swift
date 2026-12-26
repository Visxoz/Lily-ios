import Foundation

public struct JamMember: Equatable, Sendable {
    public static let unnamed = "Guest"
    public let slot: UInt8
    public let name: String

    public init(slot: UInt8, name: String) {
        self.slot = slot
        let cleaned = JamMessage.plain(name, limit: 64)
        self.name = cleaned.isEmpty ? Self.unnamed : cleaned
    }
}

public struct JamEntry: Equatable, Sendable {
    public let entryID: UInt32
    public let videoID: String
    /// Only for artwork and saving, a guest never plays it
    public let remoteID: String
    public let title: String
    public let artist: String
    public let durationS: UInt32
    public let isVideo: Bool
    public let addedBySlot: UInt8

    public init(
        entryID: UInt32, videoID: String, remoteID: String = "", title: String, artist: String, durationS: UInt32,
        isVideo: Bool, addedBySlot: UInt8
    ) {
        self.entryID = entryID
        self.videoID = videoID
        self.remoteID = remoteID
        self.title = JamMessage.plain(title, limit: 120)
        self.artist = JamMessage.plain(artist, limit: 80)
        self.durationS = durationS
        self.isVideo = isVideo
        self.addedBySlot = addedBySlot
    }
}

public struct JamState: Equatable, Sendable {
    public let queueRev: UInt32
    public let entryID: UInt32
    public let positionMs: UInt32
    public let atRelayMs: Int64
    public let playing: Bool

    public init(queueRev: UInt32, entryID: UInt32, positionMs: UInt32, atRelayMs: Int64, playing: Bool) {
        self.queueRev = queueRev
        self.entryID = entryID
        self.positionMs = positionMs
        self.atRelayMs = atRelayMs
        self.playing = playing
    }
}

public struct JamPermissions: OptionSet, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let add = Self(rawValue: 1)
    public static let control = Self(rawValue: 2)
    public static let edit = Self(rawValue: 4)
    public static let hostOnly = Self(rawValue: 8)
}

public enum JamAction: Equatable, Sendable {
    case play
    case pause
    case seek(ms: UInt32)
    case next
    case previous
    case jump(entryID: UInt32)
    case add(videoID: String, next: Bool)
    case resync
    case move(entryID: UInt32, afterEntryID: UInt32)
    case remove(entryID: UInt32)
}

public enum JamRefusal: UInt8, Sendable {
    case permission = 1
    case limit
    case unavailable
    case duplicate
    case stale
}

public enum JamMessage: Equatable, Sendable {
    package static let queueLimit = 21

    case roster(members: [JamMember], permissions: JamPermissions, recipient: UInt8? = nil)
    case queue(rev: UInt32, entries: [JamEntry])
    case state(JamState)
    case refused(JamRefusal)
    case knock(name: String)
    case request(entryID: UInt32, action: JamAction)

    var fromHost: Bool {
        switch self {
        case .roster, .queue, .state, .refused: true
        case .knock, .request: false
        }
    }

    /// Unseen, so a name made of these would look blank or like someone else's
    private static func hides(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: scalar.properties.isDefaultIgnorableCodePoint || scalar.value == 0x2800
        }
    }

    /// Emoji and Indic scripts need a few of them
    private static func joins(_ scalar: Unicode.Scalar, after last: Unicode.Scalar?) -> Bool {
        guard let last else { return false }
        return switch scalar.value {
        case 0xFE0F: last.properties.isEmoji
        case 0x200C where last.properties.canonicalCombiningClass == .virama: true
        case 0x200D: last.value == 0xFE0F || last.properties.isEmojiPresentation || last.properties.canonicalCombiningClass == .virama
        default: false
        }
    }

    static func plain(_ text: String, limit: Int) -> String {
        var clean = ""
        for scalar in text.unicodeScalars {
            guard !hides(scalar) || joins(scalar, after: clean.unicodeScalars.last) else { continue }
            clean.unicodeScalars.append(scalar)
            if clean.utf8.count > limit {
                clean.removeLast()
                break
            }
        }
        return clean.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Encode names once per change, then add each recipient inside their own seal
    struct RosterData {
        private let members: [JamMember]
        private let body: Data

        init(_ members: [JamMember], permissions: JamPermissions) throws {
            guard members.count <= 8, permissions.rawValue <= 15 else { throw YTMError.unreadable }
            self.members = members
            var body = Data()
            for member in members {
                body += Protobuf.field(1, Protobuf.field(1, Int64(member.slot)) + Protobuf.field(2, Data(member.name.utf8)))
            }
            // 1.1.0 refuses the whole roster if field 2 is over 3
            body += Protobuf.field(2, Int64(permissions.rawValue & 3))
            if permissions.rawValue > 3 { body += Protobuf.field(4, Int64(permissions.rawValue >> 2)) }
            self.body = body
        }

        func encoded(for recipient: UInt8?) throws -> Data {
            guard let recipient else { return Protobuf.field(1, body) }
            try Self.check(recipient, in: members)
            return Protobuf.field(1, body + Protobuf.field(3, Int64(recipient)))
        }

        static func check(_ recipient: UInt8, in members: [JamMember]) throws {
            guard recipient != 0, members.contains(where: { $0.slot == recipient }) else { throw YTMError.unreadable }
        }
    }

    func encoded() throws -> Data {
        let result: Data
        switch self {
        case .roster(let members, let permissions, let recipient):
            result = try RosterData(members, permissions: permissions).encoded(for: recipient)
        case .queue(let rev, let entries):
            guard entries.count <= Self.queueLimit else { throw YTMError.unreadable }
            var body = Protobuf.field(1, Int64(rev))
            for entry in entries {
                let ids = [entry.videoID, entry.remoteID].filter { !$0.isEmpty }
                guard entry.durationS <= 86_400, ids.count <= 1, ids.allSatisfy(\.isYouTubeVideoID) else {
                    throw YTMError.unreadable
                }
                var item = Protobuf.field(1, Int64(entry.entryID))
                item += Protobuf.field(2, Data(entry.videoID.utf8))
                item += Protobuf.field(3, Data(entry.title.utf8))
                item += Protobuf.field(4, Data(entry.artist.utf8))
                item += Protobuf.field(5, Int64(entry.durationS))
                item += Protobuf.field(6, entry.isVideo ? 1 : 0)
                item += Protobuf.field(7, Int64(entry.addedBySlot))
                if !entry.remoteID.isEmpty { item += Protobuf.field(8, Data(entry.remoteID.utf8)) }
                body += Protobuf.field(2, item)
            }
            result = Protobuf.field(2, body)
        case .state(let state):
            guard state.atRelayMs >= 0, state.positionMs <= 86_400_000 else { throw YTMError.unreadable }
            var body = Protobuf.field(1, Int64(state.queueRev))
            body += Protobuf.field(2, Int64(state.entryID))
            body += Protobuf.field(3, Int64(state.positionMs))
            body += Protobuf.field(4, state.atRelayMs)
            body += Protobuf.field(5, state.playing ? 1 : 0)
            result = Protobuf.field(3, body)
        case .refused(let reason):
            result = Protobuf.field(4, Protobuf.field(1, Int64(reason.rawValue)))
        case .knock(let name):
            result = Protobuf.field(10, Protobuf.field(1, Data(JamMember(slot: 0, name: name).name.utf8)))
        case .request(let entryID, let action):
            result = try Protobuf.field(11, Protobuf.field(1, Int64(entryID)) + Self.encode(action))
        }
        guard result.count <= 8_000 else { throw YTMError.unreadable }
        return result
    }

    private static func encode(_ action: JamAction) throws -> Data {
        switch action {
        case .play: return Protobuf.field(2, 1)
        case .pause: return Protobuf.field(3, 1)
        case .seek(let ms):
            guard ms <= 86_400_000 else { throw YTMError.unreadable }
            return Protobuf.field(4, Int64(ms))
        case .next: return Protobuf.field(5, 1)
        case .previous: return Protobuf.field(6, 1)
        case .jump(let entryID): return Protobuf.field(7, Int64(entryID))
        case .add(let id, let next):
            let text = try YTMusic.videoId(id)
            return Protobuf.field(8, Protobuf.field(1, Data(text.utf8)) + Protobuf.field(2, next ? 1 : 0))
        case .resync: return Protobuf.field(9, 1)
        case .move(let entryID, let afterEntryID):
            return Protobuf.field(10, Protobuf.field(1, Int64(entryID)) + Protobuf.field(2, Int64(afterEntryID)))
        case .remove(let entryID): return Protobuf.field(11, Int64(entryID))
        }
    }
}
