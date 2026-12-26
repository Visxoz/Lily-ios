import CryptoKit
import Foundation
import Testing
@testable import YTMCore

@Suite struct JamHostTests {
    private func knock(_ invite: JamInvite) throws -> (key: Data, sealed: Data) {
        let own = Curve25519.KeyAgreement.PrivateKey()
        let cipher = try JamCipher(invite: invite, own: own)
        var sequence = JamSequence()
        try sequence.reconnect()
        let message = try JamMessage.knock(name: "Listener").encoded()
        return try (own.publicKey.rawRepresentation, cipher.seal(message, sequence: &sequence))
    }

    private func participant(_ slot: UInt8) -> JamMember {
        JamMember(slot: slot, name: "Listener")
    }

    @Test func onlyApprovedKeyGetsAudioState() throws {
        var host = JamHost()
        var sequence = JamSequence()
        try sequence.reconnect()
        let first = try knock(host.invite)
        let other = try knock(host.invite)
        let bytes = try JamMessage.refused(.duplicate).encoded()
        let decision = host.knock(slot: 1, guestKey: first.key, sealed: first.sealed)
        #expect(decision == .ask(participant(1)))
        let pendingReplay = host.knock(slot: 1, guestKey: first.key, sealed: first.sealed)
        #expect(pendingReplay == .ignore)
        var unheard = host
        _ = unheard.approve(1)
        let stillKnocking = unheard.knock(slot: 1, guestKey: first.key, sealed: first.sealed)
        #expect(stillKnocking == .approve)
        let uninvited = host.joined(1, guestKey: first.key)
        #expect(uninvited == nil)
        #expect(try host.seal(bytes, to: 1, sequence: &sequence) == nil)
        let approved = host.approve(1)
        #expect(approved)
        let impostor = host.joined(1, guestKey: other.key)
        #expect(impostor == nil)
        #expect(try host.seal(bytes, to: 1, sequence: &sequence) == nil)
        let admitted = host.joined(1, guestKey: first.key)
        #expect(admitted == participant(1))
        #expect(try host.seal(bytes, to: 1, sequence: &sequence) != nil)
        let replay = host.knock(slot: 2, guestKey: first.key, sealed: first.sealed)
        #expect(replay == .deny)
        let removed = host.remove(1)
        #expect(removed)
        let afterRemoval = host.joined(1, guestKey: first.key)
        #expect(afterRemoval == nil)
        #expect(try host.seal(bytes, to: 1, sequence: &sequence) == nil)
        let removedReplay = host.knock(slot: 1, guestKey: first.key, sealed: first.sealed)
        #expect(removedReplay == .deny)
        let denied = host.knock(slot: 3, guestKey: other.key, sealed: other.sealed)
        #expect(denied == .ask(participant(3)))
        _ = host.remove(3)
        let deniedReplay = host.knock(slot: 4, guestKey: other.key, sealed: other.sealed)
        #expect(deniedReplay == .deny)
    }

    @Test func roomLimits() throws {
        var host = JamHost()
        for slot in UInt8(1)...31 {
            let peer = try knock(host.invite)
            let result = host.knock(slot: slot, guestKey: peer.key, sealed: peer.sealed)
            if slot == 5 {
                #expect(result == .ignore)
                for leaving in UInt8(1)...4 { _ = host.remove(leaving) }
            } else {
                #expect(result == .ask(participant(slot)))
                if slot > 5 { _ = host.remove(slot) }
            }
        }
        #expect(host.locked)
        let refused = try knock(host.invite)
        let locked = host.knock(slot: 32, guestKey: refused.key, sealed: refused.sealed)
        #expect(locked == .ignore)
        host.lock(false)
        let allowed = try knock(host.invite)
        let decision = host.knock(slot: 33, guestKey: allowed.key, sealed: allowed.sealed)
        #expect(decision == .ask(participant(33)))
        for _ in 34...255 { _ = host.knock(slot: 1, guestKey: refused.key, sealed: refused.sealed) }
        let exhausted = host.knock(slot: 1, guestKey: refused.key, sealed: refused.sealed)
        #expect(exhausted == .ignore)
        #expect(host.locked)
        host.lock(false)
        let late = host.knock(slot: 1, guestKey: refused.key, sealed: refused.sealed)
        #expect(late == .ignore)
        #expect(host.locked)
    }

    @Test func aBacklogOfRequestsIsDroppedPastTheRelaysLimit() throws {
        var host = JamHost()
        let own = Curve25519.KeyAgreement.PrivateKey()
        let cipher = try JamCipher(invite: host.invite, own: own)
        let key = own.publicKey.rawRepresentation
        var sequence = JamSequence()
        try sequence.reconnect()
        _ = host.knock(slot: 1, guestKey: key, sealed: try cipher.seal(JamMessage.knock(name: "Listener").encoded(), sequence: &sequence))
        _ = host.approve(1)
        _ = host.joined(1, guestKey: key)
        let request = JamMessage.request(entryID: 1, action: .next)
        func passes(at now: Int64) throws -> Bool {
            try host.request(cipher.seal(request.encoded(), sequence: &sequence), from: 1, now: now) == request
        }
        for _ in 0..<10 { #expect(try passes(at: 0)) }
        for _ in 0..<200 { #expect(try !passes(at: 0)) }
        #expect(try passes(at: 2_000))
        #expect(try !passes(at: 2_000))
    }

    @Test func aQueueWithNothingToPlayReplacesAWaitingPlayableOne() throws {
        var host = JamHost()
        let own = Curve25519.KeyAgreement.PrivateKey()
        var guest = try JamCipher(invite: host.invite, own: own)
        let key = own.publicKey.rawRepresentation
        var sequence = JamSequence()
        try sequence.reconnect()
        _ = host.knock(slot: 1, guestKey: key, sealed: try guest.seal(JamMessage.knock(name: "Listener").encoded(), sequence: &sequence))
        _ = host.approve(1)
        _ = host.joined(1, guestKey: key)
        func queue(_ rev: UInt32, videoID: String, remoteID: String) -> JamMessage {
            .queue(rev: rev, entries: [JamEntry(
                entryID: 1, videoID: videoID, remoteID: remoteID, title: "", artist: "", durationS: 0, isVideo: false, addedBySlot: 0
            )])
        }
        let blank = queue(2, videoID: "", remoteID: "abcdefghijk")
        var outbox = JamOutbox()
        try outbox.publish(queue(1, videoID: "abcdefghijk", remoteID: ""), to: [1])
        try outbox.publish(blank, to: [1])
        guard case .send(let frame) = try outbox.next(host: host, sequence: &sequence, at: 0) else {
            Issue.record("Nothing sent")
            return
        }
        // Past the frame's type and slot
        let sent = try guest.open(Data(frame.dropFirst(2)))
        #expect(try JamMessage.decode(sent) == blank)
        #expect(try outbox.next(host: host, sequence: &sequence, at: 0) == nil)
    }

    @Test func sevenGuestsAndBackpressure() throws {
        var host = JamHost()
        var sequence = JamSequence()
        try sequence.reconnect()
        for slot in UInt8(1)...8 {
            let peer = try knock(host.invite)
            let result = host.knock(slot: slot, guestKey: peer.key, sealed: peer.sealed)
            #expect(result == .ask(participant(slot)))
            let approved = host.approve(slot)
            #expect(approved == (slot < 8))
            _ = host.joined(slot, guestKey: peer.key)
        }
        var outbox = JamOutbox()
        var nonces = Set<Data>()
        let recipients = host.recipients
        #expect(recipients.count == 7)
        for index in UInt32(0)..<10 {
            let state = JamState(queueRev: 1, entryID: index, positionMs: 0, atRelayMs: 500, playing: true)
            try outbox.publish(.state(state), to: recipients)
            for _ in recipients {
                guard case .send(let bytes) = try outbox.next(host: host, sequence: &sequence, at: 0) else {
                    Issue.record("A ten song burst should fit")
                    return
                }
                nonces.insert(Data(bytes.dropFirst(2).prefix(12)))
            }
        }
        #expect(nonces.count == 70)
        // Ten frames short of the relay's 120
        for _ in 0..<40 {
            _ = outbox.enqueue(.deny(8))
            _ = try outbox.next(host: host, sequence: &sequence, at: 0)
        }
        for rev in UInt32(1)...10 {
            try outbox.publish(.queue(rev: rev, entries: []), to: [1])
            let state = JamState(queueRev: rev, entryID: rev, positionMs: 0, atRelayMs: 1, playing: true)
            try outbox.publish(.state(state), to: [1])
        }
        guard case .wait = try outbox.next(host: host, sequence: &sequence, at: 0),
              case .send = try outbox.next(host: host, sequence: &sequence, at: 500),
              case .send = try outbox.next(host: host, sequence: &sequence, at: 1_000),
              try outbox.next(host: host, sequence: &sequence, at: 1_500) == nil
        else {
            Issue.record("Keep just the newest queue and state under pressure")
            return
        }
    }
}
