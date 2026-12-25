import Synchronization

extension StreamLoader {
    /// Event-driven pacing state, sendable so cancellation handlers can wake a suspended wait safely
    final class Pace: Sendable {
        struct Waiter: Sendable {
            let whileWaiting: @Sendable (State) -> Bool
            let continuation: CheckedContinuation<Void, Never>
        }

        struct State: Sendable {
            var paced: Bool
            /// A pinned lossless file, fetched whole while it plays so seeks land on bytes held
            var eager = false
            /// The file's length, 0 while unknown
            var total: Int64 = 0
            var playbackByte: Int64 = 0
            var neededByte: Int64 = 0
            var paused = false
            var upcomingCap: Int64?
            var readPosition: Int64 = 0
            var version: UInt64 = 0
            var waiter: Waiter?

            func allowedEnd() -> Int64 {
                guard paced else { return .max }
                if eager, upcomingCap == nil, !paused { return .max }
                if let cap = upcomingCap {
                    return paused ? min(StreamLoader.pauseCushion, cap) : max(cap, neededByte)
                }
                let base = max(playbackByte, readPosition)
                // Leave room to round up a refill even if a file claims an impossible seek position
                guard base <= .max - StreamLoader.playCushion - 2 * StreamLoader.refillLength else { return .max }
                // Cold-start and paused starts stay capped until playback clears the initial range
                let allowed: Int64 = if paused {
                    base < StreamLoader.initialRangeLength ? StreamLoader.pauseCushion : base + StreamLoader.pauseCushion
                } else if base < StreamLoader.startThreshold {
                    StreamLoader.secondRangeLength
                } else {
                    refillEnd(ahead: base + StreamLoader.playCushion)
                }
                return max(allowed, neededByte)
            }

            /// The next `refillLength` multiple past the low-water mark
            private func refillEnd(ahead: Int64) -> Int64 {
                let end = (ahead / StreamLoader.refillLength + 1) * StreamLoader.refillLength
                // A refill that would leave less than another takes the end too, so the length is known a refill early
                return total > 0 && end + StreamLoader.refillLength > total ? total : end
            }

            func decision(for start: Int64) -> (allowed: Int64, wait: Bool) {
                guard paced else { return (.max, false) }
                let limit = allowedEnd()
                // A paused seek near the end skips backfilling the prefix until playback resumes
                let beforeSeek = paused && start < readPosition
                return (limit, beforeSeek || start >= limit)
            }

            func shouldWait(for start: Int64) -> Bool {
                decision(for: start).wait
            }
        }

        private let state: Mutex<State>

        init(paced: Bool, eager: Bool = false, total: Int64 = 0) {
            state = Mutex(State(paced: paced, eager: eager, total: total))
        }

        func allowedEnd() -> Int64 {
            state.withLock { $0.allowedEnd() }
        }

        func shouldWait(for start: Int64) -> Bool {
            state.withLock { $0.shouldWait(for: start) }
        }

        func decision(for start: Int64) -> (allowed: Int64, wait: Bool) {
            state.withLock { $0.decision(for: start) }
        }

        func setPaced(_ paced: Bool) {
            update { $0.paced = paced }
        }

        func setPlaybackByte(_ byte: Int64) {
            update {
                $0.playbackByte = max(byte, 0)
                $0.neededByte = 0
            }
        }

        func setPaused(_ paused: Bool) {
            update { $0.paused = paused }
        }

        func setUpcomingCap(_ cap: Int64?) {
            update { $0.upcomingCap = cap }
        }

        func setReadPosition(_ position: Int64) {
            update { $0.readPosition = max(position, 0) }
        }

        /// Raises the pacing floor so decoders needing headers, moov-at-end or unindexed seeks never starve
        func demand(upTo byte: Int64) {
            update { $0.neededByte = max($0.neededByte, byte) }
        }

        func wait(whileWaiting: @escaping @Sendable (State) -> Bool) async {
            while !Task.isCancelled {
                let (waiting, version) = state.withLock { (whileWaiting($0), $0.version) }
                guard waiting else { return }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let resumeNow = state.withLock { state -> Bool in
                            guard !Task.isCancelled, state.version == version, whileWaiting(state) else { return true }
                            state.waiter = Waiter(whileWaiting: whileWaiting, continuation: continuation)
                            return false
                        }
                        if resumeNow { continuation.resume() }
                    }
                } onCancel: {
                    self.wake()
                }
            }
        }

        private func update(_ mutate: (inout State) -> Void) {
            let continuation = state.withLock { state -> CheckedContinuation<Void, Never>? in
                mutate(&state)
                state.version &+= 1
                guard let waiter = state.waiter, !waiter.whileWaiting(state) else { return nil }
                state.waiter = nil
                return waiter.continuation
            }
            continuation?.resume()
        }

        private func wake() {
            let continuation = state.withLock { state -> CheckedContinuation<Void, Never>? in
                state.version &+= 1
                let waiter = state.waiter
                state.waiter = nil
                return waiter?.continuation
            }
            continuation?.resume()
        }
    }
}
