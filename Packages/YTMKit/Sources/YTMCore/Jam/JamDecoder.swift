import Foundation

extension JamMessage {
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 8_000 else { throw YTMError.unreadable }
        let envelope = try Fields(ArraySlice(data), through: 11, skipping: 5...9)
        let tag = try envelope.choice([1, 2, 3, 4, 10, 11])
        let body = try envelope.bytes(tag)
        switch tag {
        case 1:
            let fields = try Fields(body, through: 4, repeating: 1)
            let members = try fields.list(1, limit: 8).map { item in
                let member = try Fields(item, through: 2)
                return try JamMember(slot: member.integer(1), name: member.string(2))
            }
            // A later version's bits grant nothing here, refusing them would lock its hosts out
            let extra: UInt64 = try fields.has(4) ? fields.integer(4) : 0
            let permissions = try JamPermissions(rawValue: fields.integer(2, max: 3) | UInt8(extra & 3) << 2)
            guard Set(members.map(\.slot)).count == members.count else { throw YTMError.unreadable }
            let recipient: UInt8 = try fields.integer(3)
            try RosterData.check(recipient, in: members)
            return .roster(members: members, permissions: permissions, recipient: recipient)
        case 2:
            let fields = try Fields(body, through: 2, repeating: 2)
            let entries = try fields.list(2, limit: Self.queueLimit).map { item in
                let entry = try Fields(item, through: 8)
                let id = try entry.string(2)
                if !id.isEmpty { _ = try YTMusic.videoId(id) }
                let remoteID = try entry.has(8) ? YTMusic.videoId(entry.string(8)) : ""
                guard id.isEmpty || remoteID.isEmpty else { throw YTMError.unreadable }
                return try JamEntry(
                    entryID: entry.integer(1), videoID: id, remoteID: remoteID, title: entry.string(3), artist: entry.string(4),
                    durationS: entry.integer(5, max: 86_400), isVideo: entry.boolean(6), addedBySlot: entry.integer(7)
                )
            }
            guard Set(entries.map(\.entryID)).count == entries.count else { throw YTMError.unreadable }
            return try .queue(rev: fields.integer(1), entries: entries)
        case 3:
            let fields = try Fields(body, through: 5)
            return try .state(JamState(
                queueRev: fields.integer(1), entryID: fields.integer(2), positionMs: fields.integer(3, max: 86_400_000),
                atRelayMs: fields.integer(4), playing: fields.boolean(5)
            ))
        case 4:
            let fields = try Fields(body, through: 1)
            guard let reason = try JamRefusal(rawValue: fields.integer(1)) else { throw YTMError.unreadable }
            return .refused(reason)
        case 10:
            let fields = try Fields(body, through: 1)
            return try .knock(name: JamMember(slot: 0, name: fields.string(1)).name)
        case 11:
            let fields = try Fields(body, through: 11)
            return try .request(entryID: fields.integer(1), action: fields.action())
        default: throw YTMError.unreadable
        }
    }

    private struct Fields {
        let values: Protobuf.Fields

        init(_ bytes: ArraySlice<UInt8>, through last: UInt64, repeating repeated: UInt64? = nil, skipping gap: ClosedRange<UInt64>? = nil) throws {
            func known(_ number: UInt64) -> Bool { number <= last && gap?.contains(number) != true }
            guard let values = Protobuf.fields(of: bytes, rejectingFixed: known) else { throw YTMError.unreadable }
            var seen: UInt64 = 0
            for field in values where known(field.number) && field.number != repeated {
                let bit: UInt64 = 1 << field.number
                guard seen & bit == 0 else { throw YTMError.unreadable }
                seen |= bit
            }
            self.values = values
        }

        func choice(_ allowed: [UInt64]) throws -> UInt64 {
            var selected: UInt64?
            for field in values where allowed.contains(field.number) {
                guard selected == nil else { throw YTMError.unreadable }
                selected = field.number
            }
            guard let selected else { throw YTMError.unreadable }
            return selected
        }

        func has(_ number: UInt64) -> Bool {
            values.contains { $0.number == number }
        }

        func bytes(_ number: UInt64) throws -> ArraySlice<UInt8> {
            guard let bytes = Protobuf.bytes(number, in: values) else { throw YTMError.unreadable }
            return bytes
        }

        func list(_ number: UInt64, limit: Int) throws -> [ArraySlice<UInt8>] {
            var result: [ArraySlice<UInt8>] = []
            for field in values where field.number == number {
                guard case .bytes(let bytes) = field.value, result.count < limit else { throw YTMError.unreadable }
                result.append(bytes)
            }
            return result
        }

        func integer<T: FixedWidthInteger>(_ number: UInt64, max: T = .max) throws -> T {
            guard let raw = Protobuf.varint(number, in: values), let value = T(exactly: raw), value <= max else {
                throw YTMError.unreadable
            }
            return value
        }

        func boolean(_ number: UInt64) throws -> Bool {
            try integer(number, max: UInt8(1)) == 1
        }

        func string(_ number: UInt64) throws -> String {
            guard let text = try String(bytes: bytes(number), encoding: .utf8) else { throw YTMError.unreadable }
            return text
        }

        func action() throws -> JamAction {
            let tag = try choice([2, 3, 4, 5, 6, 7, 8, 9, 10, 11])
            switch tag {
            case 4: return try .seek(ms: integer(4, max: 86_400_000))
            case 7: return try .jump(entryID: integer(7))
            case 8:
                let add = try Fields(bytes(8), through: 2)
                return try .add(videoID: YTMusic.videoId(add.string(1)), next: add.boolean(2))
            case 10:
                let move = try Fields(bytes(10), through: 2)
                return try .move(entryID: move.integer(1), afterEntryID: move.integer(2))
            case 11: return try .remove(entryID: integer(11))
            default:
                guard try boolean(tag) else { throw YTMError.unreadable }
                switch tag {
                case 2: return .play
                case 3: return .pause
                case 5: return .next
                case 6: return .previous
                case 9: return .resync
                default: throw YTMError.unreadable
                }
            }
        }
    }
}
