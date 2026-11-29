import Foundation
import Testing
@testable import YTMCore

@Suite struct EqualiserPresetTests {
    @Test func savesReplacesAndRemovesByName() {
        var settings = Settings()
        settings.equaliserGains[0] = 6
        let saved = settings.saveEqualiserPreset(named: " Car ")
        let blank = settings.saveEqualiserPreset(named: "  ")
        #expect(saved && !blank, "an empty name saves nothing")
        settings.equaliserGains[0] = 3
        let replaced = settings.saveEqualiserPreset(named: "car")
        #expect(replaced && settings.equaliserPresets == [EqualiserPreset(name: "car", gains: settings.equaliserGains)])
        settings.removeEqualiserPreset(named: "car")
        #expect(settings.equaliserPresets.isEmpty)
    }

    @Test func refusesANewPresetOnceFull() {
        var settings = Settings()
        let all = (0..<Settings.maxEqualiserPresets).allSatisfy { settings.saveEqualiserPreset(named: "\($0)") }
        let oneMore = settings.saveEqualiserPreset(named: "One more")
        let replacement = settings.saveEqualiserPreset(named: "0")
        #expect(all && !oneMore)
        #expect(replacement, "a full list still takes a replacement")
        #expect(settings.equaliserPresets.count == Settings.maxEqualiserPresets)
    }

    @Test func readsOnlyWholePresets() throws {
        let zeros = "[0, 0, 0, 0, 0, 0, 0, 0, 0, 0]"
        let file = #"{"equaliserPresets": [{"name": "Car", "gains": \#(zeros)}, {"name": " ", "gains": \#(zeros)}, "#
            + #"{"name": "Short", "gains": [1, 2]}, {"name": 4}]}"#
        let settings = try JSONDecoder().decode(Settings.self, from: Data(file.utf8))
        #expect(settings.equaliserPresets.map(\.name) == ["Car"])
    }
}
