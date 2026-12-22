import CryptoKit
import Foundation
import Testing
@testable import YTMCore

@Suite struct JamVectors {
    private typealias Key = Curve25519.KeyAgreement.PrivateKey
    private let code = "AUBBQkNERUZHSElKS0xNTk-PQMWtto8lYkrlshTqdnpuyU2CnT17XhrRum8-ITgoXw"

    /// These bytes come from an independent implementation so clients can check both directions
    @Test func versionOne() throws {
        let host = try Key(rawRepresentation: Data(0..<32))
        let guest = try Key(rawRepresentation: Data(32..<64))
        let invite = JamInvite(secret: Data(64..<80), hostKey: host.publicKey.rawRepresentation)
        #expect(invite.code == code)
        #expect(JamInvite(code) == invite)
        #expect(invite.room.hex == "5481dc956527fe6fab10698b0102db6a")
        let key = guest.publicKey.rawRepresentation
        #expect(key.hex == "358072d6365880d1aeea329adf9121383851ed21a28e3b75e965d0d2cd166254")
        var receiver = try JamCipher(invite: invite, own: host, guestKey: key)
        var sender = try JamCipher(invite: invite, own: guest)
        var outbound = JamSequence()
        var inbound = JamSequence()
        try outbound.reconnect()
        try inbound.reconnect()
        let knock = try JamMessage.knock(name: "Ada").encoded()
        let request = try sender.seal(knock, sequence: &outbound)
        #expect(request.hex == "0000000100000000000000004d5338d00628bcde650e01d2e915f8cbac8937ddc1219a")
        let opened = try receiver.open(request)
        #expect(opened == knock)
        let refusal = try JamMessage.refused(.permission).encoded()
        let reply = try receiver.seal(refusal, sequence: &inbound)
        #expect(reply.hex == "0000000100000000000000004702c38bc4f246ae77a96a210e0c9ab30305ae4c")
        let answer = try sender.open(reply)
        #expect(answer == refusal)
    }

    @Test func confidentialityAndReplay() throws {
        let host = Key()
        let first = Key()
        let invite = JamInvite(hostKey: host.publicKey.rawRepresentation)
        var sender = try JamCipher(invite: invite, own: host, guestKey: first.publicKey.rawRepresentation)
        var receiver = try JamCipher(invite: invite, own: first)
        var other = try JamCipher(invite: invite, own: Key())
        var wrongRoom = try JamCipher(invite: JamInvite(secret: invite.secret, hostKey: Key().publicKey.rawRepresentation), own: first)
        var sequence = JamSequence()
        try sequence.reconnect()
        let plain = Data([1, 2, 3])
        let a = try sender.seal(plain, sequence: &sequence)
        let b = try sender.seal(plain, sequence: &sequence)
        let c = try sender.seal(plain, sequence: &sequence)
        try sequence.reconnect()
        let d = try sender.seal(plain, sequence: &sequence)
        #expect(throws: (any Error).self) { try sender.open(a) }
        #expect(throws: (any Error).self) { try other.open(a) }
        #expect(throws: (any Error).self) { try wrongRoom.open(a) }
        var tampered = d
        tampered[0] = 0xFF
        #expect(throws: (any Error).self) { try receiver.open(tampered) }
        let opened = try receiver.open(b)
        #expect(opened == plain)
        #expect(throws: (any Error).self) { try receiver.open(b) }
        #expect(throws: (any Error).self) { try receiver.open(a) }
        _ = try receiver.open(d)
        #expect(throws: (any Error).self) { try receiver.open(c) }
        #expect(throws: (any Error).self) { try JamCipher(invite: invite, own: host, guestKey: Data(count: 32)) }
    }

    @Test func invalidInvitesAndRedaction() throws {
        let invite = try #require(JamInvite(code))
        let wrongVersion = (Data([2]) + invite.secret + invite.hostKey).base64URLEncodedString()
        for text in [wrongVersion, String(code.dropLast()), code + "=", code + "A", String(code.dropLast()) + "/", String(code.dropLast()) + "x"] {
            #expect(JamInvite(text) == nil)
        }
        #expect(String(describing: invite) == "<redacted>")
        #expect(String(reflecting: invite) == "<redacted>")
        #expect(Mirror(reflecting: invite).children.isEmpty)
        let cipher = try JamCipher(invite: invite, own: Key())
        #expect("\(cipher)" == "<redacted>")
        #expect(String(reflecting: JamToken(bytes: invite.secret)) == "<redacted>")
    }

    @Test func exactRelay() throws {
        let host = JamConfiguration.relayHost
        for prefix in ["wss://\(host)", "wss://\(host):443"] {
            let url = try #require(URL(string: prefix + "/v1/room/123"))
            #expect(HTTP.isJamRelay(url))
            #expect(!HTTP.isAllowedSocket(url))
        }
        for prefix in [
            "ws://\(host)", "https://\(host)", "wss://\(host):444", "wss://\(host).evil",
            "wss://user@\(host)", "wss://user:a@\(host)", "wss://evil.\(host)", "wss://gateway.discord.gg",
            "wss://visx.red", "wss://other.visx.red", "wss://lily-jam-relay.lilymusic.workers.dev",
        ] {
            let url = try #require(URL(string: prefix))
            #expect(!HTTP.isJamRelay(url))
        }
    }
}
