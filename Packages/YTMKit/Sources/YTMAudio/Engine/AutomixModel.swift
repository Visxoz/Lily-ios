import Foundation
import os

protocol AutomixModel: Sendable {
    func evict(ifIdleSince moment: ContinuousClock.Instant) async
}

extension AutomixModel {
    func evict(ifIdleSince moment: ContinuousClock.Instant) async {}
}

/// Both callbacks run on the model's serial queue, so they can't release an active prediction.
final class ModelLifetime {
    private let pressure: any DispatchSourceMemoryPressure
    private let timer: any DispatchSourceTimer
    private let idleSeconds: Int
    private(set) var lastUse = ContinuousClock.now

    init(queue: DispatchSerialQueue, idleSeconds: Int = 300, release: @escaping @Sendable () -> Void) {
        self.idleSeconds = idleSeconds
        pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        timer = DispatchSource.makeTimerSource(queue: queue)
        clear()
        pressure.setEventHandler { [timer] in
            timer.schedule(deadline: .distantFuture)
            release()
        }
        timer.setEventHandler(handler: release)
        pressure.activate()
        timer.activate()
    }

    deinit {
        timer.cancel()
        pressure.cancel()
    }

    func used() {
        lastUse = .now
        timer.schedule(deadline: .now() + .seconds(idleSeconds), leeway: .seconds(min(10, idleSeconds / 10)))
    }

    func clear() {
        timer.schedule(deadline: .distantFuture)
    }
}

/// Space out transient failures and stop reopening a broken model for every song.
struct ModelLoadPolicy {
    private var failures = 0
    private var retryAfter: ContinuousClock.Instant?

    mutating func attempt<T>(_ name: String, now: ContinuousClock.Instant = .now, load: () throws -> T) -> T? {
        guard failures < 3, retryAfter.map({ now >= $0 }) ?? true else { return nil }
        do {
            let result = try load()
            self = ModelLoadPolicy()
            return result
        } catch {
            failures += 1
            retryAfter = now + .seconds(30)
            Logger.audio.error("Couldn't load \(name, privacy: .public) (\(error.localizedDescription, privacy: .private))")
            return nil
        }
    }
}
