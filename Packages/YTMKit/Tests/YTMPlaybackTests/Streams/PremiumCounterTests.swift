import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

struct PremiumCounterTests {
    private let now = ContinuousClock.now
    private let wall = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func onlyALongRunOfMissesTurnsOffAKnownPremiumAccount() {
        var counters = PremiumCounters(known: true, none: false)
        for _ in 1..<PremiumCounters.lapsedAfter { counters.recordMiss(at: wall) }
        #expect(counters.status == .premium, "a run of uploads")
        counters.recordPremium()
        for _ in 1..<PremiumCounters.lapsedAfter { counters.recordMiss(at: wall) }
        #expect(counters.status == .premium, "a Premium song starts the count again")

        counters.recordMiss(at: wall)
        #expect(counters.status == .notPremium, "a lapsed subscription")
        #expect(counters.skipped(at: now))
        let result3 = counters.takeRecheck(at: wall)
        #expect(!result3, "not due until the 24-hour cool-off ends")
    }

    @Test func checksAgainInTheBackgroundAfterTwentyFourHours() {
        var counters = PremiumCounters(known: false, none: false)
        counters.recordMiss(at: wall)
        counters.recordMiss(at: wall)
        #expect(!counters.skipped(at: now), "two songs say nothing yet")
        let result4 = counters.takeRecheck(at: wall)
        #expect(!result4, "nothing to check while unknown")
        counters.recordMiss(at: wall)
        #expect(counters.status == .notPremium)
        #expect(counters.skipped(at: now), "songs go straight to the free stream")
        let result5 = counters.takeRecheck(at: wall)
        #expect(!result5, "not due yet")

        // Ten minutes later is still well inside the 24-hour backoff
        let tooSoon = counters.takeRecheck(at: wall.addingTimeInterval(10 * 60))
        #expect(!tooSoon)

        let later = wall.addingTimeInterval(PremiumCounters.recheckEvery)
        let result6 = counters.takeRecheck(at: later)
        #expect(result6, "due once 24 hours pass")
        let result7 = counters.takeRecheck(at: later)
        #expect(!result7, "only one check at a time")
        #expect(counters.skipped(at: now), "songs still play free meanwhile")

        counters.recordPremium()
        #expect(counters.status == .premium)
        #expect(!counters.skipped(at: now))
        counters.recordMiss(at: later)
        #expect(counters.status == .premium)
    }

    @Test func aRememberedNoHonoursPersistedRecheckTimeUntilDueOrReset() {
        let future = wall.addingTimeInterval(12 * 60 * 60)
        var counters = PremiumCounters(known: false, none: true, recheckAt: future)
        #expect(counters.skipped(at: now), "no Premium request before the first song")
        let beforeDue = counters.takeRecheck(at: wall)
        #expect(!beforeDue, "persisted recheck prevents launch spam")
        let atDue = counters.takeRecheck(at: future)
        #expect(atDue, "due once the persisted timestamp passes")
        let alreadyRunning = counters.takeRecheck(at: future)
        #expect(!alreadyRunning)
        counters.resetRecheck()
        let afterReset = counters.takeRecheck(at: future)
        #expect(afterReset, "reset lets a manual quality change probe immediately")
    }

    @Test func repeatedErrorsPauseThePremiumPathForTheBackoff() {
        var counters = PremiumCounters(known: true, none: false)
        let result10 = counters.recordError(at: now)
        #expect(!result10)
        let result11 = counters.recordError(at: now)
        #expect(!result11)
        let result12 = counters.recordError(at: now)
        #expect(result12, "the third in a row")
        #expect(counters.skipped(at: now))
        #expect(!counters.skipped(at: now + PremiumCounters.backoff), "back after ten minutes")
        #expect(counters.status == .premium, "errors say nothing about the account")
    }
}
