import Foundation
import Testing
@testable import YTMCore

/// Holds work until opened, counting the runs that reached it
private actor Gate {
    private(set) var runs = 0
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        runs += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiting { waiter.resume() }
        waiting = []
    }
}

@Suite(.timeLimit(.minutes(1))) struct JoinedTests {
    /// Two waiters on `key`, the second started once the first's call is under way
    private func twoWaiters(_ joined: Joined<String, Int>, _ gate: Gate) async throws -> (Task<Int, any Error>, Task<Int, any Error>) {
        let work: @Sendable () async throws -> Int = {
            await gate.pass()
            // So a call cancelled with a waiter still on it fails the waiter
            try Task.checkCancellation()
            return 7
        }
        let first = Task { try await joined.value(for: "key", work) }
        while await gate.runs == 0 { await Task.yield() }
        let second = Task { try await joined.value(for: "key", work) }
        // Long enough for the second to join, else it would run the work again and fail the count
        try await Task.sleep(for: .milliseconds(200))
        return (first, second)
    }

    @Test func sharesOneCallWhileItRuns() async throws {
        let (joined, gate) = (Joined<String, Int>(), Gate())
        let (first, second) = try await twoWaiters(joined, gate)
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
        let (first, second) = try await twoWaiters(joined, gate)
        first.cancel()
        // At once, while the call still waits
        await #expect(throws: CancellationError.self) { try await first.value }
        await gate.open()
        #expect(try await second.value == 7)
        #expect(await gate.runs == 1)
    }
}
