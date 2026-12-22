import Foundation

/// Keep only the latest update of each kind per guest while the radio or relay catches up
struct JamOutbox: Sendable {
    private enum Kind {
        case roster
        case queue
        case state
        case refused
    }
    private struct Delivery: Sendable {
        let kind: Kind
        let slot: UInt8
        let bytes: Data
    }

    private var deliveries: [Delivery] = []
    private var commands: [JamCommand] = []
    // Under the relay's 120, as a slow link can deliver a few seconds of frames at once and too many end the Jam
    private var bucket = JamBucket(burst: 110, everyMs: 500)

    mutating func clear() {
        commands.removeAll()
        deliveries.removeAll()
    }

    mutating func discard(_ slot: UInt8) {
        deliveries.removeAll { $0.slot == slot }
    }

    mutating func enqueue(_ command: JamCommand) -> Bool {
        guard commands.count < 32 else { return false }
        commands.append(command)
        return true
    }

    mutating func publish(_ message: JamMessage, to slots: [UInt8]) throws {
        guard !slots.isEmpty else { return }
        let kind: Kind
        switch message {
        case .roster: kind = .roster
        case .queue: kind = .queue
        case .state: kind = .state
        case .refused: kind = .refused
        default: return
        }
        deliveries.removeAll {
            slots.contains($0.slot) && ($0.kind == kind || (kind == .queue && $0.kind == .state))
        }
        if case .roster(let members, let permissions, _) = message {
            let roster = try JamMessage.RosterData(members, permissions: permissions)
            for member in members where slots.contains(member.slot) {
                deliveries.append(Delivery(kind: kind, slot: member.slot, bytes: try roster.encoded(for: member.slot)))
            }
            return
        }
        let data = try message.encoded()
        for slot in slots { deliveries.append(Delivery(kind: kind, slot: slot, bytes: data)) }
    }

    enum Step {
        case send(Data)
        case wait
    }

    mutating func next(host: JamHost?, sequence: inout JamSequence, at now: Int64) throws -> Step? {
        if let command = commands.first {
            switch command {
            case .approve, .deny, .kick, .lock:
                guard bucket.take(at: now) else { return .wait }
            default: break
            }
            commands.removeFirst()
            return .send(command.data)
        }
        while let delivery = deliveries.first, let host {
            guard bucket.take(at: now) else { return .wait }
            deliveries.removeFirst()
            if let sealed = try host.seal(delivery.bytes, to: delivery.slot, sequence: &sequence) {
                return .send(JamCommand.toSlot(delivery.slot, sealed).data)
            }
        }
        return nil
    }
}
