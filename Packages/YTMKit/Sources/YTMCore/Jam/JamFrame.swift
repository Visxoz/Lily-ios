import Foundation

public enum JamClose: UInt8, Sendable {
    case ended = 1
    case hostGone
    case expired
    case removed
    case denied
    case full
    case locked
    case flooding
    case upgradeNeeded
    case unavailable
    case noSuchRoom
}

enum JamCommand: Sendable, JamSecret {
    case open(Data, JamToken)
    case knock(Data, Data)
    case resume(JamToken)
    case toSlot(UInt8, Data)
    case toHost(Data)
    case approve(UInt8)
    case deny(UInt8)
    case kick(UInt8)
    case lock(Bool)
    case end
    case time(Int64)
    case leave

    var data: Data {
        switch self {
        case .open(let key, let token): Data([0x01]) + key + token.bytes
        case .knock(let key, let bytes): Data([0x02]) + key + bytes
        case .resume(let token): Data([0x03]) + token.bytes
        case .toSlot(let slot, let bytes): Data([0x10, slot]) + bytes
        case .toHost(let bytes): Data([0x11]) + bytes
        case .approve(let slot): Data([0x20, slot])
        case .deny(let slot): Data([0x21, slot])
        case .kick(let slot): Data([0x22, slot])
        case .lock(let on): Data([0x23, on ? 1 : 0])
        case .end: Data([0x24])
        case .time(let sent): withUnsafeBytes(of: sent.bigEndian) { Data([0x30]) + Data($0) }
        case .leave: Data([0x31])
        }
    }
}

enum JamFrame: Sendable, JamSecret {
    case welcome(slot: UInt8, relay: Int64, token: JamToken, flags: UInt8)
    case wait
    case knocked(UInt8, Data, Data)
    case joined(UInt8, Data)
    case away(UInt8)
    case left(UInt8)
    case hostAway
    case hostBack
    case locked
    case closed(JamClose)
    case from(UInt8, Data)
    case fromHost(Data)
    case time(Int64, Int64)

    static let limit = 8_192

    init(_ data: Data) throws {
        guard let type = data.first, data.count <= Self.limit else { throw YTMError.unreadable }
        let body = data.dropFirst()
        let slot = body.first ?? 0
        switch type {
        case 0x81 where body.count == 26:
            guard let flags = body.last, flags <= 7 else { throw YTMError.unreadable }
            let token = JamToken(bytes: Data(body.dropFirst(9).prefix(16)))
            if slot == 0 {
                guard flags & 1 != 0, token.bytes.allSatisfy({ $0 == 0 }) else { throw YTMError.unreadable }
            } else if flags & 4 != 0 {
                throw YTMError.unreadable
            }
            self = try .welcome(slot: slot, relay: Self.timeValue(body.dropFirst()), token: token, flags: flags)
        case 0x82 where body.isEmpty: self = .wait
        case 0x83 where slot > 0 && (62...256).contains(body.count):
            self = .knocked(slot, Data(body.dropFirst().prefix(32)), Data(body.dropFirst(33)))
        case 0x84 where slot > 0 && body.count == 33:
            self = .joined(slot, Data(body.dropFirst()))
        case 0x85 where slot > 0 && body.count == 1: self = .away(slot)
        case 0x86 where slot > 0 && body.count == 1: self = .left(slot)
        case 0x87 where body.isEmpty: self = .hostAway
        case 0x88 where body.isEmpty: self = .hostBack
        case 0x89 where body.count == 1:
            guard let reason = JamClose(rawValue: slot) else { throw YTMError.unreadable }
            self = .closed(reason)
        case 0x8A where body.isEmpty: self = .locked
        case 0x90 where slot > 0 && (30...512).contains(body.count):
            self = .from(slot, Data(body.dropFirst()))
        case 0x91 where (29...8_190).contains(body.count):
            self = .fromHost(Data(body))
        case 0x92 where body.count == 16:
            self = try .time(Self.timeValue(body), Self.timeValue(body.suffix(8)))
        default: throw YTMError.unreadable
        }
    }

    private static func timeValue(_ data: Data) throws -> Int64 {
        let number = data.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard let value = Int64(exactly: number) else { throw YTMError.unreadable }
        return value
    }
}
