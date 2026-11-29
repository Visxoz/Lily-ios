import Foundation
import Testing
@testable import YTMCore

@Suite struct MeteredQualityTests {
    private func decode(_ json: String) throws -> Settings {
        try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
    }

    @Test func mobileDataTakesTheOneQualityOfOlderVersions() throws {
        #expect(try decode(#"{"quality": "low"}"#).meteredQuality == .low)
        #expect(try decode(#"{"quality": "low", "meteredQuality": "normal"}"#).meteredQuality == .normal)
        #expect(try decode("{}").meteredQuality == .high)
    }

    @Test func picksTheQualityForTheNetwork() {
        var settings = Settings()
        settings.meteredQuality = .low
        #expect(settings.quality(metered: true) == .low)
        #expect(settings.quality(metered: false) == .high)
    }
}
