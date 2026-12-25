#if os(macOS)
import Foundation
import Testing
@testable import YTMAudio
@testable import YTMCore

/// Opt in to a real install from the public release without touching the app's model folder.
struct AutomixDownloadTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LILY_TEST_MODEL_DOWNLOADS"] == "1"))
    func downloadsCompilesAndRunsTheReleaseModels() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let progress = PercentReport { _ in }
        try await AutomixModels.install(in: folder, progress: progress)
        let firstInstall = AutomixModels.installed(in: folder)
        let beats = try #require(firstInstall.beats)
        let alternate = folder.appending(path: "retry.mlmodelc", directoryHint: .isDirectory)
        let tracker = BeatTracker(url: alternate)
        // Fail foreground preparation, then make the model available to the independent CPU configuration.
        #expect(await !tracker.prepare())
        try FileManager.default.createSymbolicLink(at: alternate, withDestinationURL: beats)
        let mel = [Float](repeating: 0, count: BeatMel.windowFrames * BeatMel.bands)
        _ = try await tracker.seed(mel, cpuOnly: { true })
        await #expect(throws: (any Error).self) { try await tracker.seed(mel, cpuOnly: { false }) }
        _ = try await tracker.seed(mel, cpuOnly: { true })

        // Simulate the old app. A fresh beat download would remove this marker.
        let marker = beats.appending(path: "existing")
        try Data().write(to: marker)
        try FileManager.default.removeItem(at: #require(firstInstall.events))
        try FileManager.default.removeItem(at: #require(firstInstall.vocals))
        try await AutomixModels.install(in: folder, progress: PercentReport { _ in })
        let updated = AutomixModels.installed(in: folder)
        #expect(updated.isComplete && FileManager.default.fileExists(atPath: marker.path))
        let events = try #require(updated.events)
        let vocals = try #require(updated.vocals)
        let reader = SingingReader(eventsURL: events, vocalsURL: vocals)
        let silence = VocalAudio(mono: [Float](repeating: 0, count: 48_000 * 7), side: nil, rate: 48_000)
        let result = try await reader.read(silence)
        #expect(result.cues.detail == .singing && result.seed == nil)
        #expect(result.cues.vocals(rate: 1, frames: 7).isEmpty)

        let audio = VocalAudio(mono: vowel(), side: nil, rate: 22_050)
        let first = try VocalModel(.events, url: events).scores(audio)
        let second = try VocalModel(.vocals, url: vocals).scores(audio)
        #expect(first.count == 300 && second.count == 1_292)
        #expect(first[100..<200].max() ?? 0 > 0.02)
        #expect(second[175..<345].max() ?? 0 > 0.1)
        #expect(second.prefix(100).allSatisfy { $0 < 0.01 })
    }

    /// A vowel with vibrato and some quiet either side.
    private func vowel() -> [Float] {
        var samples = [Float](repeating: 0, count: 12 * 22_050)
        var phase = 0.0
        for i in 0...(9 * 22_050) {
            let time = Double(i) / 22_050
            let pitch = 165 * (1 + 0.025 * sin(11 * .pi * time) + 0.15 * sin(2 * time))
            phase += 2 * .pi * pitch / 22_050
            if i < 3 * 22_050 { continue }
            var sample = 0.0
            for h in 1...29 {
                let hz = pitch * Double(h)
                let a = (hz - 820) / 80, b = (hz - 1_300) / 100, c = (hz - 2_400) / 170
                let level = 0.22 + exp(-0.5 * a * a) + exp(-0.5 * b * b) + exp(-0.5 * c * c)
                sample += sin(Double(h) * phase) * level / Double(h)
            }
            samples[i] = Float(sample * (0.66 + 0.25 * sin(16 * time)))
        }
        return samples
    }
}
#endif
