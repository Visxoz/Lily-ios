import Foundation
import Testing
@testable import YTMCore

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
    private func twoWaiters(_ joined: Joined<String, Int>, _ gate: CallGate) async -> (Task<Int, any Error>, Task<Int, any Error>) {
        let work: @Sendable () async throws -> Int = {
            await gate.enter()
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

    @Test func joinsOnlyAnExistingCallAndKeepsItAlive() async throws {
        let joined = Joined<String, Int>()
        let gate = CallGate()
        let first = Task {
            try await joined.value(for: "key") {
                await gate.enter()
                return 2
            }
        }
        await gate.waitUntilEntered()
        #expect(try await joined.runningValue(for: "absent") == nil)
        let lookup = Task { try await joined.runningValue(for: "key") }
        while await joined.waiterCount < 2 { await Task.yield() }
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        await gate.open()
        #expect(try await lookup.value == 2)
        #expect(try await joined.runningValue(for: "key") == nil)
        #expect(await joined.waiterCount == 0)
    }

    @Test func sharesOneCallWhileItRuns() async throws {
        let (joined, gate) = (Joined<String, Int>(), CallGate())
        let (first, second) = await twoWaiters(joined, gate)
        await gate.open()
        #expect(try await first.value == 7)
        #expect(try await second.value == 7)
        #expect(await gate.runs == 1)
        let again = try await joined.value(for: "key") {
            await gate.enter()
            return 8
        }
        #expect(again == 8)
        #expect(await gate.runs == 2, "not a cache: once ended, it runs again")
    }

    @Test func aCancelledWaiterLeavesTheCallToTheOther() async throws {
        let (joined, gate) = (Joined<String, Int>(), CallGate())
        let (first, second) = await twoWaiters(joined, gate)
        first.cancel()
        // At once, while the call still waits
        await #expect(throws: CancellationError.self) { try await first.value }
        await gate.open()
        #expect(try await second.value == 7)
        #expect(await gate.runs == 1)
    }
}

@Suite(.timeLimit(.minutes(1))) struct CachedReadsTests {
    @Test func honoursExpiryAndEvictsTheLeastRecentlyUsed() {
        let cache = CachedReads<Int, String>(limit: 2, lifetime: .seconds(10))
        let now = ContinuousClock.now
        cache.store("first", for: 1, now: now)
        cache.store("second", for: 2, now: now)
        #expect(cache.cached(1, now: now + .seconds(9)) == "first")
        cache.store("third", for: 3, now: now + .seconds(9))
        #expect(cache.cached(2, now: now + .seconds(9)) == nil)
        #expect(cache.cached(1, now: now + .seconds(10)) == nil)
        #expect(cache.cached(3, now: now + .seconds(10)) == "third")
    }

    @Test func refreshReplacesAnAnswerOnlyOnSuccess() async throws {
        let cache = CachedReads<String, Int>(limit: 1)
        #expect(try await cache.value(for: "a") { 1 } == 1)
        #expect(try await cache.value(for: "a") { 2 } == 1)
        await #expect(throws: URLError.self) {
            try await cache.value(for: "a", reload: true) { throw URLError(.timedOut) }
        }
        #expect(try await cache.value(for: "a") { 3 } == 1)
        #expect(try await cache.value(for: "a", reload: true) { 4 } == 4)
        #expect(cache.cached("a") == 4)
    }

    @Test func lastReaderLeavingDoesNotLetLateWorkOverwriteANewAnswer() async throws {
        let cache = CachedReads<String, Int>(limit: 1)
        let gate = CallGate()
        let (cancelled, signal) = AsyncStream.makeStream(of: Bool.self)
        let reader = Task {
            try await cache.value(for: "a") {
                await gate.enter()
                signal.yield(Task.isCancelled)
                return 1
            }
        }
        await gate.waitUntilEntered()
        reader.cancel()
        await #expect(throws: CancellationError.self) { try await reader.value }
        #expect(try await cache.value(for: "a") { 2 } == 2)
        await gate.open()
        var iterator = cancelled.makeAsyncIterator()
        #expect(await iterator.next() == true)
        #expect(cache.cached("a") == 2)
    }

    @Test func aLateReplyCanOnlyFillTheDepartingAccountsCache() async throws {
        let api = YTMusic(auth: GoogleAuth(persists: false))
        let old = api.apiCache
        let gate = CallGate()
        let reader = Task {
            try await old.suggestions.value(for: "phrase") {
                await gate.enter()
                return ["old"]
            }
        }
        await gate.waitUntilEntered()
        api.clearAccountState()
        await gate.open()
        #expect(try await reader.value == ["old"])
        #expect(api.apiCache.suggestions.cached("phrase") == nil)
    }
}
