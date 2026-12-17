import Foundation

/// Work under way shared by everyone waiting on it, not a cache
package actor Joined<Key: Hashable & Sendable, Value: Sendable> {
    package enum Priority: Sendable {
        case normal
        case background(promote: @Sendable () -> Void)
    }

    private struct Call {
        /// So a cancelled call ending late never answers a newer one's waiters
        let id: UInt64
        let task: Task<Void, Never>
        var priority: Priority
        var waiters: [UInt64: CheckedContinuation<Value, any Error>]
    }

    private var calls: [Key: Call] = [:]
    private var nextID: UInt64 = 0

    package init() {}

    package var waiterCount: Int { calls.values.reduce(0) { $0 + $1.waiters.count } }

    func isRunning(_ key: Key) -> Bool { calls[key] != nil }

    /// A change of account can retire a whole set of calls while unrelated readers carry on
    func cancel(where matches: @Sendable (Key) -> Bool) {
        for (key, call) in calls where matches(key) {
            call.task.cancel()
            finish(key, id: call.id, with: .failure(CancellationError()))
        }
    }

    /// A rating lookup can answer a lyrics request without starting another call
    func runningValue(for key: Key, priority: Priority = .normal) async throws -> Value? {
        try Task.checkCancellation()
        guard isRunning(key) else { return nil }
        return try await wait(for: key, priority: priority)
    }

    /// A cancelled caller stops waiting at once, the work ends with the last
    /// `joining` is a broader call whose answer suits this caller too, so it's shared when already running
    package func value(
        for key: Key, joining broader: Key? = nil, priority: Priority = .normal,
        _ work: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        if let broader, calls[broader] != nil { return try await wait(for: broader, priority: priority) }
        if calls[key] == nil {
            let id = nextID
            nextID += 1
            let task = Task {
                let result: Result<Value, any Error>
                do {
                    result = .success(try await work())
                } catch {
                    result = .failure(error)
                }
                finish(key, id: id, with: result)
            }
            calls[key] = Call(id: id, task: task, priority: priority, waiters: [:])
        }
        return try await wait(for: key, priority: priority)
    }

    private func wait(for key: Key, priority: Priority) async throws -> Value {
        let id = nextID
        nextID += 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Still on the actor, so neither finish nor leave can run before registration
                guard calls[key] != nil else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if case .normal = priority, case .background(let promote) = calls[key]?.priority {
                    calls[key]?.priority = .normal
                    promote()
                }
                calls[key]?.waiters[id] = continuation
            }
        } onCancel: {
            Task { await self.leave(key, id: id) }
        }
    }

    private func finish(_ key: Key, id: UInt64, with result: Result<Value, any Error>) {
        guard calls[key]?.id == id, let call = calls.removeValue(forKey: key) else { return }
        for waiter in call.waiters.values { waiter.resume(with: result) }
    }

    private func leave(_ key: Key, id: UInt64) {
        guard let waiter = calls[key]?.waiters.removeValue(forKey: id) else { return }
        waiter.resume(throwing: CancellationError())
        if calls[key]?.waiters.isEmpty == true {
            calls.removeValue(forKey: key)?.task.cancel()
        }
    }
}
