import CryptoKit
import Foundation

/// One counter for every recipient, consumed before sealing even if the socket then drops
struct JamSequence: Sendable {
    private(set) var connection: UInt32 = 0
    private var counter: UInt64 = 0

    mutating func reconnect() throws {
        guard connection < .max else { throw YTMError.unreadable }
        connection += 1
        counter = 0
    }

    mutating func next() throws -> ChaChaPoly.Nonce {
        guard connection > 0, counter < .max else { throw YTMError.unreadable }
        defer { counter += 1 }
        var bytes = withUnsafeBytes(of: connection.bigEndian) { Data($0) }
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }
}

struct JamCipher: Sendable, JamSecret {
    private let toHost: SymmetricKey
    private let toGuest: SymmetricKey
    private let context: Data
    private let hosting: Bool
    private var lastNonce = Data()

    init(invite: JamInvite, own: Curve25519.KeyAgreement.PrivateKey, guestKey: Data? = nil) throws {
        hosting = guestKey != nil
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: guestKey ?? invite.hostKey)
        let shared = try own.sharedSecretFromKeyAgreement(with: peer)
        guard shared.withUnsafeBytes({ $0.reduce(UInt8(0), |) }) != 0 else { throw YTMError.unreadable }
        let room = invite.room
        let info = Data("lily-jam pair v1".utf8) + room + (guestKey ?? own.publicKey.rawRepresentation) + invite.hostKey
        let pair = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: invite.secret, sharedInfo: info, outputByteCount: 32)
        toHost = HKDF<SHA256>.deriveKey(inputKeyMaterial: pair, info: Data("lily-jam g2h".utf8), outputByteCount: 32)
        toGuest = HKDF<SHA256>.deriveKey(inputKeyMaterial: pair, info: Data("lily-jam h2g".utf8), outputByteCount: 32)
        context = Data("lily-jam".utf8) + Data([JamInvite.version]) + room
    }

    func seal(_ data: Data, sequence: inout JamSequence) throws -> Data {
        try ChaChaPoly.seal(
            data, using: hosting ? toGuest : toHost, nonce: sequence.next(),
            authenticating: context + Data([hosting ? 1 : 0])
        ).combined
    }

    mutating func hostWentAway() {
        // A returning host opens a new socket, so even delayed frames from the old one are stale
        guard !hosting, !lastNonce.isEmpty else { return }
        lastNonce = Data(lastNonce.prefix(4)) + Data(repeating: .max, count: 8)
    }

    mutating func open(_ bytes: Data) throws -> Data {
        let nonce = bytes.prefix(12)
        guard nonce.count == 12, nonce.prefix(4).contains(where: { $0 != 0 }),
              lastNonce.lexicographicallyPrecedes(nonce)
        else { throw YTMError.unreadable }
        let data = try ChaChaPoly.open(
            ChaChaPoly.SealedBox(combined: bytes), using: hosting ? toHost : toGuest,
            authenticating: context + Data([hosting ? 0 : 1])
        )
        // Never let an unauthenticated counter advance the replay window
        lastNonce = Data(nonce)
        return data
    }
}
