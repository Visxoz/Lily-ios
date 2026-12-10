import ActivityKit
import Foundation
import os
import Synchronization

private nonisolated let lyricWorkerLog = Logger(subsystem: "Lily", category: "lyrics")

/// Serialises ActivityKit XPC calls through one off-main loop, coalescing rapid updates in place
final class LyricActivityWorker: Sendable {
    nonisolated struct Snapshot: Sendable {
        let id: String
        let state: LyricActivity.ContentState
        let stale: Date?
        let phase: ActivityState
    }

    nonisolated enum StartOutcome: Sendable {
        case started(String)
        case retryVisibility
        case failed
    }

    private nonisolated struct ReconcileRequest: Sendable {
        let epoch: UInt64
        let adopting: Bool
        let onState: @Sendable @MainActor (String, ActivityState) -> Void
        let onComplete: @Sendable @MainActor (Snapshot?) -> Void
    }

    private nonisolated struct StartRequest: Sendable {
        let epoch: UInt64
        let content: ActivityContent<LyricActivity.ContentState>
        let onState: @Sendable @MainActor (String, ActivityState) -> Void
        let onComplete: @Sendable @MainActor (StartOutcome) -> Void
    }

    private nonisolated enum Step: Sendable {
        case reconcile(ReconcileRequest)
        case end([@Sendable @MainActor () -> Void])
        case start(StartRequest)
        case update(id: String, content: ActivityContent<LyricActivity.ContentState>)
    }

    private nonisolated struct Mailbox: Sendable {
        var epoch: UInt64 = 0
        var reconcile: ReconcileRequest?
        var pendingEnd = false
        var endWaiters: [@Sendable @MainActor () -> Void] = []
        var start: StartRequest?
        var update: (id: String, content: ActivityContent<LyricActivity.ContentState>)?
        var activeID: String?
        var stateTask: Task<Void, Never>?
        var running = false
    }

    private let mailbox = Mutex(Mailbox())

    nonisolated func reconcile(
        adopting: Bool,
        onState: @escaping @Sendable @MainActor (String, ActivityState) -> Void,
        onComplete: @escaping @Sendable @MainActor (Snapshot?) -> Void
    ) {
        enqueue {
            $0.epoch += 1
            $0.reconcile = ReconcileRequest(epoch: $0.epoch, adopting: adopting, onState: onState, onComplete: onComplete)
        }
    }

    nonisolated func start(
        content: ActivityContent<LyricActivity.ContentState>,
        onState: @escaping @Sendable @MainActor (String, ActivityState) -> Void,
        onComplete: @escaping @Sendable @MainActor (StartOutcome) -> Void
    ) {
        enqueue {
            $0.epoch += 1
            $0.start = StartRequest(epoch: $0.epoch, content: content, onState: onState, onComplete: onComplete)
            $0.update = nil
        }
    }

    nonisolated func update(id: String, content: ActivityContent<LyricActivity.ContentState>) {
        enqueue { $0.update = (id, content) }
    }

    nonisolated func end(completion: (@Sendable @MainActor () -> Void)? = nil) {
        enqueue {
            $0.epoch += 1
            $0.start = nil
            $0.update = nil
            $0.stateTask?.cancel()
            $0.stateTask = nil
            $0.activeID = nil
            $0.pendingEnd = true
            if let completion { $0.endWaiters.append(completion) }
        }
    }

    /// Captures live IDs synchronously and starts ending them so termination can overlap with other cleanups
    nonisolated func beginEndingNow(in group: DispatchGroup) {
        let ids = Set(Activity<LyricActivity>.activities.map(\.id))
        mailbox.withLock {
            $0.epoch += 1
            $0.reconcile = nil
            $0.start = nil
            $0.update = nil
            $0.pendingEnd = false
            $0.endWaiters.removeAll()
            $0.stateTask?.cancel()
            $0.stateTask = nil
            $0.activeID = nil
        }
        guard !ids.isEmpty else { return }
        group.enter()
        Task.detached(priority: .high) {
            await Self.endActivities(ids: ids)
            group.leave()
        }
    }

    /// Captures live IDs synchronously and ends only those concurrently so a thawed task never kills newer ones
    nonisolated func endNow(timeout: TimeInterval) {
        let group = DispatchGroup()
        beginEndingNow(in: group)
        _ = group.wait(timeout: .now() + timeout)
    }

    private nonisolated func enqueue(_ mutate: (inout Mailbox) -> Void) {
        let launch = mailbox.withLock { box -> Bool in
            mutate(&box)
            guard !box.running else { return false }
            box.running = true
            return true
        }
        if launch { Task.detached { await self.drain() } }
    }

    private nonisolated func nextStep() -> Step? {
        mailbox.withLock { box in
            while true {
                if let req = box.reconcile {
                    box.reconcile = nil
                    return .reconcile(req)
                }
                if box.pendingEnd {
                    box.pendingEnd = false
                    let waiters = box.endWaiters
                    box.endWaiters.removeAll()
                    return .end(waiters)
                }
                if let req = box.start {
                    box.start = nil
                    return .start(req)
                }
                if let pending = box.update {
                    box.update = nil
                    if box.activeID == pending.id { return .update(id: pending.id, content: pending.content) }
                    continue
                }
                box.running = false
                return nil
            }
        }
    }

    @concurrent private nonisolated func drain() async {
        while let step = nextStep() {
            switch step {
            case .reconcile(let req):
                let snapshot = await Self.reconcileActivities(adopting: req.adopting)
                let adopted = snapshot.flatMap { attach(id: $0.id, expectedEpoch: req.epoch, onState: req.onState) ? $0 : nil }
                if let dropped = snapshot, adopted == nil { await Self.endActivity(id: dropped.id) }
                await req.onComplete(adopted)
            case .end(let waiters):
                let ids = Set(Activity<LyricActivity>.activities.map(\.id))
                if !ids.isEmpty { await Self.endActivities(ids: ids) }
                for waiter in waiters { await waiter() }
            case .start(let req):
                let existing = Set(Activity<LyricActivity>.activities.map(\.id))
                if !existing.isEmpty { await Self.endActivities(ids: existing) }
                guard mailbox.withLock({ $0.epoch == req.epoch }) else {
                    await req.onComplete(.failed)
                    continue
                }
                let outcome = Self.requestActivity(content: req.content)
                if case .started(let id) = outcome, !attach(id: id, expectedEpoch: req.epoch, onState: req.onState) {
                    await Self.endActivity(id: id)
                    await req.onComplete(.failed)
                    continue
                }
                await req.onComplete(outcome)
            case .update(let id, let content):
                await Self.updateActivity(id: id, content: content)
            }
        }
    }

    private nonisolated func attach(
        id: String, expectedEpoch: UInt64, onState: @escaping @Sendable @MainActor (String, ActivityState) -> Void
    ) -> Bool {
        mailbox.withLock { box in
            guard box.epoch == expectedEpoch else { return false }
            box.stateTask?.cancel()
            box.activeID = id
            box.stateTask = Task.detached { await Self.observeState(id: id, onState: onState) }
            return true
        }
    }

    @concurrent nonisolated private static func reconcileActivities(adopting: Bool) async -> Snapshot? {
        var kept: Snapshot?
        var staleIDs: Set<String> = []
        for existing in Activity<LyricActivity>.activities {
            if adopting, kept == nil, existing.activityState == .active || existing.activityState == .stale {
                kept = Snapshot(
                    id: existing.id, state: existing.content.state,
                    stale: existing.content.staleDate, phase: existing.activityState
                )
            } else {
                staleIDs.insert(existing.id)
            }
        }
        if !staleIDs.isEmpty { await endActivities(ids: staleIDs) }
        return kept
    }

    nonisolated private static func requestActivity(
        content: ActivityContent<LyricActivity.ContentState>
    ) -> StartOutcome {
        do {
            return .started(try Activity<LyricActivity>.request(attributes: LyricActivity(), content: content).id)
        } catch ActivityAuthorizationError.visibility {
            return .retryVisibility
        } catch {
            lyricWorkerLog.warning("Live Activity could not start: \(error.localizedDescription, privacy: .public)")
            return .failed
        }
    }

    @concurrent nonisolated private static func updateActivity(
        id: String, content: ActivityContent<LyricActivity.ContentState>
    ) async {
        guard let target = Activity<LyricActivity>.activities.first(where: { $0.id == id }) else { return }
        await target.update(content)
    }

    @concurrent nonisolated private static func observeState(
        id: String, onState: @escaping @Sendable @MainActor (String, ActivityState) -> Void
    ) async {
        guard let target = Activity<LyricActivity>.activities.first(where: { $0.id == id }) else { return }
        for await phase in target.activityStateUpdates {
            guard !Task.isCancelled else { return }
            await onState(id, phase)
        }
    }

    @concurrent nonisolated private static func endActivity(id: String) async {
        guard let target = Activity<LyricActivity>.activities.first(where: { $0.id == id }) else { return }
        await target.end(nil, dismissalPolicy: .immediate)
    }

    @concurrent nonisolated private static func endActivities(ids: Set<String>) async {
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { await endActivity(id: id) } }
        }
    }
}
