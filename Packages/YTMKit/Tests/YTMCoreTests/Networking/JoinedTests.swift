import Foundation
import Testing
@testable import YTMCore

/// Holds work until opened, counting the runs that reached it
private actor Gate {
    private(set) var runs = 0
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var entered: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        runs += 1
        for waiter in entered { waiter.resume() }
        entered = []
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func waitUntilEntered() async {
        guard runs == 0 else { return }
        await withCheckedContinuation { entered.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiting { waiter.resume() }
        waiting = []
    }
}

@Suite(.timeLimit(.minutes(1))) struct JoinedTests {
    /// Runs on the actor right before `value`, so a subsequent actor turn executes only after the waiter is registered
    private static func joinOnActor(
        _ joined: isolated Joined<String, Int>, key: String,
        entered: AsyncStream<Void>.Continuation,
        work: @escaping @Sendable () async throws -> Int
    ) async throws -> Int {
        entered.yield()
        return try await joined.value(for: key, work)
    }

    /// Serialises behind any synchronous work already running on the actor
    private static func syncOnActor(_ joined: isolated Joined<String, Int>) {}

    /// Two waiters, the second joining the first's call under way
    private func twoWaiters(_ joined: Joined<String, Int>, _ gate: Gate) async -> (Task<Int, any Error>, Task<Int, any Error>) {
        let work: @Sendable () async throws -> Int = {
            await gate.pass()
            // So a cancelled call fails a waiter still on it
            try Task.checkCancellation()
            return 7
        }
        let first = Task { try await joined.value(for: "key", work) }
        await gate.waitUntilEntered()
        let (entered, markEntered) = AsyncStream.makeStream(of: Void.self)
        let second = Task { try await Self.joinOnActor(joined, key: "key", entered: markEntered, work: work) }
        var iterator = entered.makeAsyncIterator()
        _ = await iterator.next()
        await Self.syncOnActor(joined)
        return (first, second)
    }

    @Test func sharesOneCallWhileItRuns() async throws {
        let (joined, gate) = (Joined<String, Int>(), Gate())
        let (first, second) = await twoWaiters(joined, gate)
        await gate.open()
        #expect(try await first.value == 7)
        #expect(try await second.value == 7)
        #expect(await gate.runs == 1)
        let again = try await joined.value(for: "key") {
            await gate.pass()
            return 8
        }
        #expect(again == 8)
        #expect(await gate.runs == 2, "not a cache: once ended, it runs again")
    }

    @Test func aCancelledWaiterLeavesTheCallToTheOther() async throws {
        let (joined, gate) = (Joined<String, Int>(), Gate())
        let (first, second) = await twoWaiters(joined, gate)
        first.cancel()
        // At once, while the call still waits
        await #expect(throws: CancellationError.self) { try await first.value }
        await gate.open()
        #expect(try await second.value == 7)
        #expect(await gate.runs == 1)
    }
}
