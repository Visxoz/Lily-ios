import Foundation

/// Work under way, each shared by everyone waiting for its answer, not a cache as the next caller after it ends
/// starts it again
actor Joined<Key: Hashable & Sendable, Value: Sendable> {
    private struct Call {
        /// Its starter's ID, so a cancelled call that ends late never answers a newer one's waiters
        let id: UInt64
        let task: Task<Void, Never>
        /// Told the answer when it comes, or a cancellation if they stop waiting
        var waiters: [UInt64: CheckedContinuation<Value, any Error>]
    }

    private var calls: [Key: Call] = [:]
    private var nextID: UInt64 = 0

    /// Starts `work` unless already under way, a cancelled caller stops waiting at once and the work ends with the last
    func value(for key: Key, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let id = nextID
        nextID += 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Still on this actor, so `leave` can only run once this has registered the waiter
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if calls[key] != nil {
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
                    calls[key] = Call(id: id, task: task, waiters: [id: continuation])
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
