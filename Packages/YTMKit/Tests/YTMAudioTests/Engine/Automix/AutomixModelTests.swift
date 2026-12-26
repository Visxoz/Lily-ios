import Foundation
import Testing
@testable import YTMAudio

struct AutomixModelTests {
    @Test func backsOffAfterFailuresAndResetsOnSuccess() {
        let start = ContinuousClock.now
        var policy = ModelLoadPolicy()
        var attempts = 0
        func load(at second: Int, succeeds: Bool = false) -> Bool? {
            policy.attempt("test model", now: start + .seconds(second)) {
                attempts += 1
                guard succeeds else { throw VocalError.unavailable }
                return true
            }
        }

        let first = load(at: 0)
        let tooSoon = load(at: 29)
        #expect(first == nil && tooSoon == nil && attempts == 1)
        let recovered = load(at: 30, succeeds: true)
        #expect(recovered == true && attempts == 2)
        for time in [31, 61, 91, 121, 151] {
            let failure = load(at: time)
            #expect(failure == nil)
        }
        #expect(attempts == 5)
    }

    @Test(.timeLimit(.minutes(1))) func releasesIdleWeightsOnTheModelsQueue() async {
        let queue = DispatchSerialQueue(label: "Lily.tests.idle")
        let (calls, callback) = AsyncStream<Void>.makeStream()
        let lifetime = ModelLifetime(queue: queue, idleSeconds: 0) {
            dispatchPrecondition(condition: .onQueue(queue))
            callback.yield()
            callback.finish()
        }
        lifetime.used()
        var iterator = calls.makeAsyncIterator()
        let released: Void? = await iterator.next()
        #expect(released != nil)
        lifetime.clear()
    }
}
