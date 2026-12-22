import Synchronization
import YTMCore
@testable import YTMPlayback

final class FakeJam: JamConnection {
    private let pair = AsyncStream<JamEvent>.makeStream()
    private let clock = Mutex<Int64>(1_000_000)
    private let sent = Mutex<[(JamMessage, UInt8?)]>([])
    private let commands = Mutex<[String]>([])
    var now: Int64 {
        get { clock.withLock { $0 } }
        set { clock.withLock { $0 = newValue } }
    }

    var updates: AsyncStream<JamEvent> { pair.stream }
    var relayNowMs: Int64? { now }
    var received: [JamMessage] { sent.withLock { $0.map(\.0) } }
    var controls: [String] { commands.withLock { $0 } }

    func emit(_ event: JamEvent) { pair.continuation.yield(event) }
    func start() {}
    func end() {
        commands.withLock { $0.append("end") }
        pair.continuation.finish()
    }

    func approve(_ slot: UInt8) { commands.withLock { $0.append("approve \(slot)") } }
    func deny(_ slot: UInt8) { commands.withLock { $0.append("deny \(slot)") } }
    func remove(_ slot: UInt8) { commands.withLock { $0.append("remove \(slot)") } }
    func lock(_ on: Bool) { commands.withLock { $0.append("lock \(on)") } }

    func send(_ message: JamMessage, to slot: UInt8?) {
        sent.withLock { $0.append((message, slot)) }
    }
}
