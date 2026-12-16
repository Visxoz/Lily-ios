import Foundation

/// Work under way shared by everyone waiting on it, not a cache
actor Joined<Key: Hashable & Sendable, Value: Sendable> {
    enum Priority: Sendable {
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

    var waiterCount: Int { calls.values.reduce(0) { $0 + $1.waiters.count } }

    /// A cancelled caller stops waiting at once, the work ends with the last
    func value(for key: Key, priority: Priority = .normal, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let id = nextID
        nextID += 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Still on the actor, so `leave` runs after the waiter is registered
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if calls[key] != nil {
                    if case .normal = priority, case .background(let promote) = calls[key]?.priority {
                        calls[key]?.priority = .normal
                        promote()
                    }
                    calls[key]?.waiters[id] = continuation
                } else {
                    let task = Task {
                        let result: Result<Value, any Error>
                        do {
                            result = .success(try await work())
                        } catch {
                            result = .failure(error)
                        }
                        finish(key, id: id, with: result)
                    }
                    calls[key] = Call(id: id, task: task, priority: priority, waiters: [id: continuation])
                }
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
