import Foundation
import Testing
@testable import YTMCore

@Suite struct MeteredQualityTests {
    @Test func mobileDataTakesTheOneQualityOfOlderVersions() throws {
        #expect(try settings(#"{"quality": "low"}"#).meteredQuality == .low)
        #expect(try settings(#"{"quality": "low", "meteredQuality": "normal"}"#).meteredQuality == .normal)
        #expect(try settings("{}").meteredQuality == .high)
    }

    @Test func picksTheQualityForTheNetwork() {
        var settings = Settings()
        settings.meteredQuality = .low
        #expect(settings.quality(metered: true) == .low)
        #expect(settings.quality(metered: false) == .high)
    }
}
