import Synchronization

/// Hands its waiter the first outcome only, whether it ends before or after the wait begins
final class Race<T: Sendable>: Sendable {
    private enum State {
        case idle
        case waiting(CheckedContinuation<T, any Error>)
        case ended(Result<T, any Error>)
        case done
    }

    private let state = Mutex(State.idle)

    func wait() async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let ended = state.withLock { state -> Result<T, any Error>? in
                guard case .ended(let result) = state else {
                    state = .waiting(continuation)
                    return nil
                }
                state = .done
                return result
            }
            if let ended { continuation.resume(with: ended) }
        }
    }

    func end(_ result: Result<T, any Error>) {
        let waiting = state.withLock { state -> CheckedContinuation<T, any Error>? in
            switch state {
            case .idle:
                state = .ended(result)
                return nil
            case .waiting(let continuation):
                state = .done
                return continuation
            case .ended, .done:
                return nil
            }
        }
        waiting?.resume(with: result)
    }
}
