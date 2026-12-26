import Foundation
import Testing
@testable import YTMCore

@Suite struct JamMessageTests {
    private let id = "abcdefghijk"
    private typealias Wire = Protobuf

    @Test func roundTripAndTruncation() throws {
        let state = JamState(queueRev: .max, entryID: .max, positionMs: 86_400_000, atRelayMs: .max, playing: true)
        let actions: [JamAction] = [.play, .pause, .seek(ms: 86_400_000), .next, .previous, .jump(entryID: .max), .add(videoID: id, next: true), .resync,
                                    .move(entryID: .max, afterEntryID: 0), .remove(entryID: .max)]
        let entries = (0..<21).map { index in
            JamEntry(entryID: UInt32(index), videoID: index < 2 ? "" : id, remoteID: index == 1 ? id : "", title: String(repeating: "🎻", count: 60),
                     artist: String(repeating: "a", count: 100), durationS: 86_400, isVideo: true, addedBySlot: .max)
        }
        let members = (0..<8).map { JamMember(slot: UInt8($0), name: "Guest") }
        var messages: [JamMessage] = [
            .state(state), .queue(rev: .max, entries: entries), .roster(members: members, permissions: [.add, .control], recipient: 7),
            .roster(members: members, permissions: [.add, .control, .edit, .hostOnly], recipient: 7),
            .knock(name: "Guest"), .refused(.duplicate)
        ]
        messages += actions.map { .request(entryID: .max, action: $0) }
        for message in messages {
            let data = try message.encoded()
            #expect(try JamMessage.decode(data) == message)
            #expect(try JamMessage.decode(data + Wire.field(12, 1)) == message)
            for count in 0..<data.count {
                let result = try? JamMessage.decode(data.prefix(count))
                if result != nil { Issue.record("Accepted a truncated payload"); break }
            }
        }
        #expect(entries[0].title.utf8.count == 120)
        #expect(entries[0].artist.utf8.count == 80)
    }

    @Test func textAndIdentifiers() throws {
        let controls = "\u{0}\u{1f}\u{7f}\u{202e}\u{202c}\u{2067}\u{200e}\u{2028}\n"
        let bad = Wire.field(10, Wire.field(1, Data(controls.utf8)))
        #expect(try JamMessage.decode(bad) == .knock(name: "Guest"))
        let long = String(repeating: "🛹", count: 200)
        let name = Wire.field(10, Wire.field(1, Data(("A" + controls + long).utf8)))
        #expect(try JamMessage.decode(name) == .knock(name: "A" + String(long.prefix(15))))
        let unseen = "\u{3164}\u{115F}\u{1160}\u{FFA0}\u{2800}\u{034F}\u{200D}\u{FE0F}\u{AD}\u{E0061}"
        #expect(JamMember(slot: 1, name: unseen).name == "Guest")
        #expect(JamMember(slot: 1, name: "A" + unseen + "da\u{200D}").name == "Ada")
        for name in ["👩🏽\u{200D}💻", "🏳️\u{200D}🌈", "❤️\u{200D}🔥", "ශ\u{0DCA}\u{200D}රී", "Zoë", "김민준", "さくら", "Владимир"] {
            #expect(Array(JamMember(slot: 1, name: name).name.unicodeScalars) == Array(name.unicodeScalars))
        }
        for id in ["", "abcdefghij", "abcdefghijkl", "abcd.efghij", "youtube.com"] {
            let add = Wire.field(1, Data(id.utf8)) + Wire.field(2, 1)
            let request = Wire.field(11, Wire.field(1, 0) + Wire.field(8, add))
            #expect(throws: (any Error).self) { try JamMessage.decode(request) }
            if !id.isEmpty {
                let data = queue(videoID: id)
                #expect(throws: (any Error).self) { try JamMessage.decode(data) }
            }
        }
    }

    private func queue(
        videoID: String = "", duration: Int64 = 0, entry: Int64 = 0, slot: Int64 = 0,
        rev: Int64 = 0, isVideo: Int64 = 0, count: Int = 1, extra: Data = Data()
    ) -> Data {
        var item = Wire.field(1, entry) + Wire.field(2, Data(videoID.utf8))
        item += Wire.field(3, Data()) + Wire.field(4, Data())
        item += Wire.field(5, duration) + Wire.field(6, isVideo) + Wire.field(7, slot) + extra
        var body = Wire.field(1, rev)
        for _ in 0..<count { body += Wire.field(2, item) }
        return Wire.field(2, body)
    }

    /// Sent to a guest in slot 7, on top of the `count` members from `slot`
    private func roster(slot: Int64 = 0, permissions: Int64 = 0, count: Int = 1, recipient: Data = Protobuf.field(3, 7)) -> Data {
        var body = Wire.field(2, permissions) + Wire.field(1, Wire.field(1, 7) + Wire.field(2, Data()))
        for i in 0..<count {
            body += Wire.field(1, Wire.field(1, slot + Int64(i)) + Wire.field(2, Data()))
        }
        return Wire.field(1, body + recipient)
    }

    @Test func rosterBindsOneGuest() throws {
        let valid = Wire.field(3, 255)
        _ = try JamMessage.decode(roster(slot: 255, recipient: valid))
        for recipient in [Data(), Wire.field(3, 0), Wire.field(3, 3), Wire.field(3, 256), Wire.field(3, -1), Wire.field(3, Data()), valid + valid] {
            #expect(throws: (any Error).self) { try JamMessage.decode(roster(slot: 255, recipient: recipient)) }
        }
    }

    @Test func anEntryNeverCarriesBothIDsOrABadRemoteOne() throws {
        let remote = Wire.field(8, Data(id.utf8))
        let entry = JamEntry(entryID: 0, videoID: "", remoteID: id, title: "", artist: "", durationS: 0, isVideo: false, addedBySlot: 0)
        #expect(try JamMessage.decode(queue(extra: remote)) == .queue(rev: 0, entries: [entry]))
        let bad = ["", "abcdefghij", "abcdefghijkl", "abcd.efghij", "youtube.com"].map { Wire.field(8, Data($0.utf8)) }
        for extra in bad + [Wire.field(8, 1), remote + remote] {
            #expect(throws: (any Error).self) { try JamMessage.decode(queue(extra: extra)) }
        }
        #expect(throws: (any Error).self) { try JamMessage.decode(queue(videoID: id, extra: remote)) }
        for (videoID, remoteID) in [(id, id), ("", "youtube.com")] {
            let entry = JamEntry(entryID: 0, videoID: videoID, remoteID: remoteID, title: "", artist: "", durationS: 0, isVideo: false, addedBySlot: 0)
            #expect(throws: (any Error).self) { try JamMessage.queue(rev: 0, entries: [entry]).encoded() }
        }
    }

    @Test func newPermissionsStayOutOfTheFieldOlderGuestsCheck() throws {
        let members = [JamMember(slot: 7, name: "Guest")]
        for raw: UInt8 in 0...15 {
            let data = try JamMessage.roster(members: members, permissions: JamPermissions(rawValue: raw), recipient: 7).encoded()
            let envelope = try #require(Wire.fields(of: ArraySlice(data)))
            let body = try #require(Wire.bytes(1, in: envelope))
            let fields = try #require(Wire.fields(of: body))
            #expect(Wire.varint(2, in: fields) == UInt64(raw & 3))
            #expect(Wire.varint(4, in: fields) == (raw > 3 ? UInt64(raw >> 2) : nil))
        }
        #expect(throws: (any Error).self) {
            try JamMessage.roster(members: members, permissions: JamPermissions(rawValue: 16), recipient: 7).encoded()
        }
    }

    @Test func aLaterVersionsPermissionsGrantNothingAndRefuseNothing() throws {
        for extra: Int64 in [7, .max, -1] {
            let data = roster(recipient: Wire.field(3, 7) + Wire.field(4, extra))
            guard case .roster(_, let permissions, _) = try JamMessage.decode(data) else {
                Issue.record("Not a roster")
                return
            }
            #expect(permissions == [.edit, .hostOnly])
        }
    }

    @Test func anOlderHostAllowsNeitherEditingNorHostOnly() throws {
        guard case .roster(_, let permissions, _) = try JamMessage.decode(roster(permissions: 3)) else {
            Issue.record("Not a roster")
            return
        }
        #expect(permissions == [.add, .control])
        #expect(throws: (any Error).self) { try JamMessage.decode(roster(recipient: Wire.field(3, 7) + Wire.field(4, Data()))) }
    }

    @Test func hostOnlyAndEditFieldsAreReadOnceAndOnlyAsTheirOwnType() throws {
        func request(_ action: Data) -> Data { Wire.field(11, Wire.field(1, 0) + action) }
        let recipient = Wire.field(3, 7), bits = Wire.field(4, 1)
        let move = Wire.field(10, Wire.field(1, 1) + Wire.field(2, 2)), remove = Wire.field(11, 1)
        for data in [roster(recipient: recipient + bits), request(move), request(remove)] { _ = try JamMessage.decode(data) }
        let invalid = [
            roster(recipient: recipient + bits + bits),
            // Field 4 as fixed32, then as fixed64
            roster(recipient: recipient + Data([0x25]) + Data(count: 4)), roster(recipient: recipient + Data([0x21]) + Data(count: 8)),
            request(Wire.field(11, Data([1]))), request(move + move), request(remove + remove),
        ]
        for data in invalid { #expect(throws: (any Error).self) { try JamMessage.decode(data) } }
    }

    private func state(_ number: UInt64, _ value: Int64) -> Data {
        var body = Data()
        for field in UInt64(1)...5 { body += Wire.field(field, field == number ? value : 0) }
        return Wire.field(3, body)
    }

    @Test func ranges() throws {
        let largest = Int64(UInt32.max)
        let tests: [(Int64, (Int64) -> Data)] = [
            (255, { roster(slot: $0) }), (3, { roster(permissions: $0) }),
            (255, { queue(slot: $0) }), (86_400, { queue(duration: $0) }), (1, { queue(isVideo: $0) }),
            (largest, { queue(entry: $0) }), (largest, { queue(rev: $0) }),
            (largest, { state(1, $0) }), (largest, { state(2, $0) }),
            (86_400_000, { state(3, $0) }), (.max, { state(4, $0) }), (1, { state(5, $0) }),
            (86_400_000, { Wire.field(11, Wire.field(1, 0) + Wire.field(4, $0)) }),
            (largest, { Wire.field(11, Wire.field(1, $0) + Wire.field(7, 0)) }),
            (largest, { Wire.field(11, Wire.field(1, 0) + Wire.field(7, $0)) }),
            (largest, { Wire.field(11, Wire.field(1, 0) + Wire.field(10, Wire.field(1, $0) + Wire.field(2, 0))) }),
            (largest, { Wire.field(11, Wire.field(1, 0) + Wire.field(10, Wire.field(1, 0) + Wire.field(2, $0))) }),
            (largest, { Wire.field(11, Wire.field(1, 0) + Wire.field(11, $0)) }),
            (1, { next in
                let add = Wire.field(1, Data(id.utf8)) + Wire.field(2, next)
                return Wire.field(11, Wire.field(1, 0) + Wire.field(8, add))
            }),
        ]
        for (limit, make) in tests {
            for n in [0, limit] { _ = try JamMessage.decode(make(n)) }
            for n in [limit &+ 1, -1] {
                #expect(throws: (any Error).self) { try JamMessage.decode(make(n)) }
            }
        }
    }

    @Test func onlyKnownRefusalsAndTrueActionFlags() throws {
        for n: Int64 in [0, 1, 5, 6, -1] {
            let data = Wire.field(4, Wire.field(1, n))
            if n == 1 || n == 5 {
                _ = try JamMessage.decode(data)
            } else {
                #expect(throws: (any Error).self) { try JamMessage.decode(data) }
            }
        }
        for tag: UInt64 in [2, 3, 5, 6, 9] {
            for n: Int64 in [0, 2, -1] {
                let data = Wire.field(11, Wire.field(1, 0) + Wire.field(tag, n))
                #expect(throws: (any Error).self) { try JamMessage.decode(data) }
            }
        }
    }

    @Test func hostileFields() {
        let knock = Wire.field(10, Wire.field(1, Data()))
        let overflow = Data([0x20] + [UInt8](repeating: 0x80, count: 9) + [0x02])
        let invalid = [
            queue(count: 22), roster(slot: 0, count: 9), queue(count: 2),
            Wire.field(10, Wire.field(1, Data([0xFF]))), Wire.field(10, Wire.field(1, Data(count: 8_000))),
            knock + knock, knock + Data([0]), knock + overflow,
            Wire.field(11, Wire.field(1, 0) + Wire.field(2, 1) + Wire.field(3, 1)),
            Wire.field(11, Wire.field(1, 0) + Wire.field(10, Wire.field(1, 1))),
            Wire.field(11, Wire.field(1, 0) + Wire.field(10, Wire.field(1, 1) + Wire.field(2, 2)) + Wire.field(11, 1)),
            Wire.field(10, Wire.field(1, Data()) + Data([0x0D, 1, 2, 3, 4])),
        ]
        for data in invalid { #expect(throws: (any Error).self) { try JamMessage.decode(data) } }
        var seed: UInt64 = 77
        for count in 0..<512 {
            var bytes = Data()
            for _ in 0..<count {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                bytes.append(UInt8(truncatingIfNeeded: seed >> 32))
            }
            _ = try? JamMessage.decode(bytes)
            _ = try? JamFrame(bytes)
        }
    }

    @Test func framesAndClock() throws {
        let welcome = Data([0x81]) + Data(count: 25) + Data([5])
        _ = try JamFrame(welcome)
        var invalid = [Data(), Data([0x81]), Data([0x85, 0]), Data([0x89, 0])]
        invalid.append(welcome + Data([0]))
        invalid.append(Data([0x90, 1]) + Data(count: 512))
        invalid.append(Data([0x91]) + Data(count: 8_192))
        invalid.append(Data([0x92]) + Data(repeating: 255, count: 16))
        for data in invalid {
            #expect(throws: (any Error).self) { try JamFrame(data) }
        }
        var clock = JamClock()
        clock.sample(sent: 0, received: 1_001, relay: 2_100)
        #expect(clock.relayTime(at: 1_001) == nil)
        clock.sample(sent: 1_000, received: 1_200, relay: 2_000)
        clock.sample(sent: 1_200, received: 1_250, relay: 2_225)
        clock.sample(sent: 1_400, received: 1_600, relay: 2_700)
        #expect(clock.relayTime(at: 1_700) == 2_700)
        clock.reset(seed: .max, at: 3)
        #expect(clock.relayTime(at: 10) == .max)
    }
}
