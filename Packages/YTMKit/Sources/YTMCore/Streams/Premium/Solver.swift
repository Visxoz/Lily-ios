import CryptoKit
import Foundation
import JavaScriptCore
import Synchronization

/// Reuses one warmed context per player script on a serial queue, limits checked only between JavaScript steps so one
/// huge native repeat or fill can overshoot, as JavaScriptCore has no heap limit and iOS no separate process
enum Solver {
    struct Solution: Sendable, Equatable {
        let n: String?
        let signature: String?
    }

    static let timeLimit: Duration = .seconds(2)
    /// A solve needs about 2 MB, the cap is on the whole app's footprint, which other work can grow meanwhile
    static let memoryLimit: UInt64 = 64 << 20
    /// Drops the warmed context once playback goes quiet so YouTube's code doesn't sit in memory
    static let idleTimeout: Duration = .seconds(5 * 60)
    /// How often, in seconds, the limits are checked while a script runs
    fileprivate static let checkInterval = 0.05

    private static let shared = Runner(idleTimeout: idleTimeout)

    static func solve(_ code: String, n: String?, signature: String?) async throws -> Solution {
        try await shared.solve(code, n: n, signature: signature)
    }

    /// Drops the shared warmed context on its serial queue without blocking the caller
    static func evict() {
        shared.drop()
    }

    /// Holds one warmed context strictly on its serial queue, evicted on idle, memory pressure or any failure
    final class Runner: @unchecked Sendable {
        // `@unchecked`, all mutable state and JavaScriptCore calls stay on `queue`
        private struct Warmed {
            let digest: SHA256Digest
            let byteCount: Int
            let context: JSContext
            let solvers: JSValue
        }

        private let queue: DispatchQueue
        private let idleTimeout: Duration
        private let timeLimit: Duration
        private let onEvict: (@Sendable () -> Void)?
        private let memoryPressure: any DispatchSourceMemoryPressure
        private var warmed: Warmed?
        private var idleEvict: DispatchWorkItem?

        init(
            idleTimeout: Duration = Solver.idleTimeout,
            timeLimit: Duration = Solver.timeLimit,
            label: String = "Lily.Solver",
            onEvict: (@Sendable () -> Void)? = nil
        ) {
            self.idleTimeout = idleTimeout
            self.timeLimit = timeLimit
            self.onEvict = onEvict
            let queue = DispatchQueue(label: label, qos: .userInitiated)
            self.queue = queue
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
            memoryPressure = source
            source.setEventHandler { [weak self] in
                self?.evictNow()
            }
            source.resume()
        }

        deinit {
            idleEvict?.cancel()
            memoryPressure.cancel()
        }

        func solve(_ code: String, n: String?, signature: String?) async throws -> Solution {
            try Task.checkCancellation()
            guard n != nil || signature != nil else { return Solution(n: nil, signature: nil) }
            let cancelled = CancelFlag()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    queue.async {
                        guard !cancelled.isCancelled else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        continuation.resume(with: Result {
                            try self.solveNow(code, n: n, signature: signature, cancelled: cancelled)
                        })
                    }
                }
            } onCancel: {
                cancelled.cancel()
            }
        }

        /// Drops any cached context right away, handy for tests mirroring eviction
        func evict() async {
            await withCheckedContinuation { continuation in
                queue.async {
                    self.evictNow()
                    continuation.resume()
                }
            }
        }

        /// Queues an eviction without waiting, safe to call from the main actor
        func drop() {
            queue.async { [weak self] in
                self?.evictNow()
            }
        }

        private func evictNow() {
            idleEvict?.cancel()
            idleEvict = nil
            guard warmed != nil else { return }
            warmed = nil
            onEvict?()
        }

        private func scheduleEviction() {
            idleEvict?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.evictNow()
            }
            idleEvict = work
            queue.asyncAfter(deadline: .now() + idleTimeout.dispatchInterval, execute: work)
        }

        /// Keeps a 32-byte digest instead of the full 200-500 KB player script
        private static func digest(_ code: String) -> SHA256Digest {
            code.utf8.withContiguousStorageIfAvailable { bytes in
                var hasher = SHA256()
                hasher.update(bufferPointer: UnsafeRawBufferPointer(bytes))
                return hasher.finalize()
            } ?? SHA256.hash(data: Data(code.utf8))
        }

        private func solveNow(_ code: String, n: String?, signature: String?, cancelled: CancelFlag) throws -> Solution {
            idleEvict?.cancel()
            idleEvict = nil

            let byteCount = code.utf8.count
            let digest = Self.digest(code)
            let existing = warmed?.byteCount == byteCount && warmed?.digest == digest ? warmed : nil
            if existing == nil { warmed = nil }

            let limits: Limits
            do {
                limits = try Limits(timeLimit: timeLimit, cancelled: cancelled)
            } catch {
                evictNow()
                throw error
            }

            let context: JSContext
            if let existing {
                context = existing.context
            } else {
                guard let fresh = JSContext() else {
                    throw YTMError(.unplayable, String(localized: "The Premium stream couldn't be unlocked: JavaScriptCore didn't start."))
                }
                context = fresh
            }

            do {
                let (solvers, solution) = try withExtendedLifetime(limits) {
                    let group = JSContextGetGroup(context.jsGlobalContextRef)
                    limits.arm(group)
                    defer { limits.disarm(group) }
                    func check() throws {
                        switch limits.stop {
                        case .cancelled:
                            throw CancellationError()
                        case .limit(let reason):
                            throw YTMError(.unplayable, reason)
                        case nil:
                            break
                        }
                        if cancelled.isCancelled { throw CancellationError() }
                        if let exception = context.exception {
                            throw Solver.failure(exception.toString())
                        }
                    }
                    let solvers: JSValue?
                    if let existing {
                        solvers = existing.solvers
                    } else {
                        context.evaluateScript("(function (_result) {\n" + code + "\n})(globalThis.__s = {});")
                        try check()
                        solvers = context.objectForKeyedSubscript("__s")
                    }
                    func call(_ name: String, _ input: String) throws -> String {
                        let result = solvers?.objectForKeyedSubscript(name)?.call(withArguments: [input])
                        try check()
                        guard let result, result.isString, let value = result.toString() else {
                            throw YTMError(.unplayable, String(localized: "The Premium stream couldn't be unlocked: the \(name) function gave no answer."))
                        }
                        return value
                    }
                    let solution = try Solution(n: n.map { try call("n", $0) }, signature: signature.map { try call("sig", $0) })
                    return (solvers, solution)
                }
                if existing != nil {
                    scheduleEviction()
                } else if let solvers, solvers.isObject {
                    warmed = Warmed(digest: digest, byteCount: byteCount, context: context, solvers: solvers)
                    scheduleEviction()
                } else {
                    evictNow()
                }
                return solution
            } catch {
                evictNow()
                throw error
            }
        }
    }

    /// JavaScriptCore's text stays untranslated
    private static func failure(_ exception: String?) -> YTMError {
        guard let exception else { return YTMError(.unplayable, String(localized: "The Premium stream couldn't be unlocked.")) }
        let reason = exception.hasSuffix(".") ? exception : exception + "."
        return YTMError(.unplayable, String(localized: "The Premium stream couldn't be unlocked: \(reason)"))
    }
}

/// Shared cancel flag between the caller's task cancellation handler and the solver queue
private final class CancelFlag: Sendable {
    private let state = Mutex(false)

    var isCancelled: Bool { state.withLock { $0 } }

    func cancel() {
        state.withLock { $0 = true }
    }
}

private extension Duration {
    /// For `DispatchQueue.asyncAfter`, clamped to whole milliseconds without overflowing
    var dispatchInterval: DispatchTimeInterval {
        guard self > .zero else { return .milliseconds(0) }
        let (seconds, attoseconds) = components
        let (secMs, mulOverflow) = seconds.multipliedReportingOverflow(by: 1000)
        let (ms, addOverflow) = secMs.addingReportingOverflow(attoseconds / 1_000_000_000_000_000)
        guard !mulOverflow, !addOverflow else { return .never }
        return .milliseconds(Int(clamping: ms))
    }
}

/// The watchdog's C API is only in JavaScriptCore's private header, so it is looked up at run time, without it nothing
/// is solved, as a runaway player could never be stopped
private final class Limits {
    enum Stop {
        case cancelled
        case limit(String)
    }

    private typealias ShouldTerminate = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
    private typealias SetLimit = @convention(c) (JSContextGroupRef?, Double, ShouldTerminate?, UnsafeMutableRawPointer?) -> Void
    private typealias ClearLimit = @convention(c) (JSContextGroupRef?) -> Void

    let deadline: ContinuousClock.Instant
    let memoryCeiling = Limits.footprint() + Solver.memoryLimit
    private let cancelled: CancelFlag
    private let setLimit: SetLimit
    /// Why the script was stopped, read once it has returned
    private(set) var stop: Stop?

    /// Minus two is `RTLD_DEFAULT`, which Swift doesn't import
    private static let found = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit")
        .map { unsafeBitCast($0, to: SetLimit.self) }
    private static let foundClear = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupClearExecutionTimeLimit")
        .map { unsafeBitCast($0, to: ClearLimit.self) }

    init(timeLimit: Duration = Solver.timeLimit, cancelled: CancelFlag) throws {
        guard let found = Self.found else {
            throw YTMError(.unplayable, String(localized: "The Premium stream couldn't be unlocked: JavaScriptCore can't limit the player."))
        }
        deadline = ContinuousClock.now + timeLimit
        self.cancelled = cancelled
        setLimit = found
    }

    /// The watchdog calls back once per limit set, so each check that lets the script carry on sets the next,
    /// unretained as `disarm` clears the callback before `self` can leave scope
    func arm(_ group: JSContextGroupRef?) {
        setLimit(group, Solver.checkInterval, { context, info in
            guard let context, let info else { return true }
            let limits = Unmanaged<Limits>.fromOpaque(info).takeUnretainedValue()
            guard !limits.exceeded() else { return true }
            limits.arm(JSContextGetGroup(JSContextGetGlobalContext(context)))
            return false
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    /// Clears the watchdog and its unretained pointer once a solve finishes, so a reused context never keeps a stale hook
    func disarm(_ group: JSContextGroupRef?) {
        if let clear = Self.foundClear {
            clear(group)
        } else {
            setLimit(group, .infinity, nil, nil)
        }
    }

    private func exceeded() -> Bool {
        if cancelled.isCancelled {
            stop = .cancelled
        } else if ContinuousClock.now > deadline {
            stop = .limit(String(localized: "The Premium stream couldn't be unlocked: the player took too long."))
        } else if Self.footprint() > memoryCeiling {
            stop = .limit(String(localized: "The Premium stream couldn't be unlocked: the player used too much memory."))
        }
        return stop != nil
    }

    /// The app's memory footprint, as the system counts it against its limit
    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
