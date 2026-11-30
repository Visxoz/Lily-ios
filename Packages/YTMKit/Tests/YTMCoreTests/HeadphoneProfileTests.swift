import Foundation
import Testing
@testable import YTMCore

@Suite struct HeadphoneProfileTests {
    private let correction: [Float] = [6, 0, -4, 0, 0, 0, 0, 0, 7, -12]

    @Test func addsTheCorrectionToTheUsersBandsOnItsDeviceAlone() {
        var settings = Settings()
        settings.equaliserGains = [3, 0, 0, 0, 0, 0, 0, 0, 8, -2]
        settings.saveHeadphoneProfile(HeadphoneProfile(device: "buds", name: "Buds", gains: correction))
        let elsewhere = settings.equaliser(on: "speaker")
        #expect(!elsewhere.enabled && elsewhere.gains == settings.equaliserGains, "as before")
        let alone = settings.equaliser(on: "buds")
        #expect(alone.enabled && alone.gains == correction, "flat beneath it with the equaliser off")
        settings.equaliserEnabled = true
        #expect(settings.equaliser(on: "buds").gains == [9, 0, -4, 0, 0, 0, 0, 0, 15, -14], "the unit clamps the sum")
        settings.headphoneProfiles[0].on = false
        #expect(settings.equaliser(on: "buds").gains == settings.equaliserGains)
    }

    @Test func keepsOnePerDeviceAndTheNewest() {
        var settings = Settings()
        for index in 0...Settings.maxHeadphoneProfiles {
            settings.saveHeadphoneProfile(HeadphoneProfile(device: "\(index)", name: "", gains: correction))
        }
        settings.saveHeadphoneProfile(HeadphoneProfile(device: "5", name: "Again", gains: correction))
        #expect(settings.headphoneProfiles.count == Settings.maxHeadphoneProfiles)
        #expect(settings.headphoneProfile(for: "0") == nil, "the oldest went")
        #expect(settings.headphoneProfiles.last?.name == "Again")
        settings.removeHeadphoneProfile(for: "5")
        #expect(settings.headphoneProfile(for: "5") == nil)
    }

    @Test func readsOnlyWholeProfiles() throws {
        let file = #"{"headphoneProfiles": [{"device": "a", "name": "A", "gains": [0, 0, 0, 0, 0, 0, 0, 0, 0, 1], "on": true}, "#
            + #"{"device": "b", "name": "B", "gains": [1, 2], "on": true}, {"device": 4}]}"#
        let settings = try JSONDecoder().decode(Settings.self, from: Data(file.utf8))
        #expect(settings.headphoneProfiles.map(\.device) == ["a"])
    }
}
