import CryptoKit
import Foundation

/// The relay can report a connection, only our own approval makes it a recipient
struct JamHost: JamSecret, Sendable {
    private struct Peer: Sendable {
        let member: JamMember
        var cipher: JamCipher
        var failures = JamMinute(2)
        // The relay's own limit, as its backlog lands all at once when a suspended phone wakes
        var bucket = JamBucket(burst: 10, everyMs: 2_000)
        var approved = false
        var online = false
    }

    private let key = Curve25519.KeyAgreement.PrivateKey()
    let token = JamToken(bytes: JamToken.random(.bits256))
    let invite: JamInvite
    private var seen = Set<Data>()
    private var slots: [UInt8: Data] = [:]
    private var peers: [Data: Peer] = [:]
    private(set) var missing = Set<UInt8>()
    private var knocks = 0
    private var attempts = 0
    private(set) var locked = false

    init() {
        invite = JamInvite(hostKey: key.publicKey.rawRepresentation)
    }

    var recipients: [UInt8] {
        peers.values.compactMap { $0.online && $0.approved ? $0.member.slot : nil }
    }

    var pending: [UInt8] {
        peers.values.compactMap { $0.approved ? nil : $0.member.slot }
    }

    mutating func beginReplay() {
        missing = Set(peers.values.map { $0.member.slot })
    }

    enum Decision: Equatable {
        case ignore
        case deny
        case approve
        case ask(JamMember)
    }

    mutating func knock(slot: UInt8, guestKey: Data, sealed: Data) -> Decision {
        if slots[slot] == guestKey, let peer = peers[guestKey], !peer.online {
            missing.remove(slot)
            // Still knocking means the relay never heard our approval
            return peer.approved ? .approve : .ignore
        }
        guard attempts < 255 else {
            locked = true
            return .ignore
        }
        attempts += 1
        let fresh = seen.insert(guestKey).inserted
        guard fresh, slots[slot] == nil else { return .deny }
        guard !locked, knocks < 30, pending.count < 4 else { return .ignore }
        slots[slot] = guestKey
        knocks += 1
        if knocks == 30 { locked = true }
        guard var cipher = try? JamCipher(invite: invite, own: key, guestKey: guestKey),
              let bytes = try? cipher.open(sealed),
              case .knock(let name) = try? JamMessage.decode(bytes)
        else { return .deny }
        let member = JamMember(slot: slot, name: name)
        peers[guestKey] = Peer(member: member, cipher: cipher)
        return .ask(member)
    }

    mutating func lock(_ on: Bool) {
        if locked, !on { knocks = 0 }
        locked = on
    }

    mutating func approve(_ slot: UInt8) -> Bool {
        guard let key = slots[slot], peers[key]?.approved == false, peers.values.count(where: { $0.approved }) < 7 else {
            return false
        }
        peers[key]?.approved = true
        return true
    }

    mutating func joined(_ slot: UInt8, guestKey: Data) -> JamMember? {
        guard slots[slot] == guestKey, peers[guestKey]?.approved == true, peers[guestKey]?.online == false else { return nil }
        missing.remove(slot)
        peers[guestKey]?.online = true
        return peers[guestKey]?.member
    }

    mutating func away(_ slot: UInt8) -> Bool {
        guard let key = slots[slot], peers[key]?.approved == true else { return false }
        missing.remove(slot)
        peers[key]?.online = false
        return true
    }

    mutating func remove(_ slot: UInt8) -> Bool {
        guard let key = slots[slot] else { return false }
        missing.remove(slot)
        return peers.removeValue(forKey: key) != nil
    }

    func seal(_ data: Data, to slot: UInt8, sequence: inout JamSequence) throws -> Data? {
        guard let key = slots[slot], let peer = peers[key], peer.online, peer.approved else { return nil }
        return try peer.cipher.seal(data, sequence: &sequence)
    }

    mutating func request(_ sealed: Data, from slot: UInt8, now: Int64) throws -> JamMessage? {
        guard let key = slots[slot], peers[key]?.online == true, peers[key]?.approved == true,
              peers[key]?.bucket.take(at: now) == true else { return nil }
        guard let bytes = try? peers[key]?.cipher.open(sealed),
              let message = try? JamMessage.decode(bytes), case .request = message
        else {
            guard peers[key]?.failures.accept(at: now) == true else { throw YTMError.unreadable }
            return nil
        }
        return message
    }
}
