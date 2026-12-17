import Foundation
import Testing
@testable import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

struct AutomixMemoryTests {
    @Test func keepsAnalysesPerFileAndDropsTheLeastRecentlyUsed() throws {
        let start = Date.now
        var memory = AutomixMemory()
        let unsized = memory.keep(AutomixAnalyses(), for: "song-0", bytes: 0)
        #expect(!unsized, "a file of unknown size is never kept")
        for index in 0..<AutomixMemory.limit {
            _ = memory.keep(AutomixAnalyses(), for: "song-\(index)", bytes: 100, now: start + Double(index))
        }
        let reencoded = memory.analyses(for: "song-0", bytes: 99)
        #expect(reencoded == nil, "another encode under the same key")
        let used = memory.analyses(for: "song-0", bytes: 100, now: start + 10_000)
        #expect(used != nil)
        let kept = memory.keep(AutomixAnalyses(), for: "new", bytes: 100, now: start + 10_001)
        #expect(kept)
        let dropped = memory.analyses(for: "song-1", bytes: 100)
        #expect(dropped == nil, "the least recently used made room")
        let survivor = memory.analyses(for: "song-0", bytes: 100)
        #expect(survivor != nil, "a lookup counts as a use")

        var read = try JSONDecoder().decode(AutomixMemory.self, from: JSONEncoder().encode(memory))
        let decoded = read.analyses(for: "new", bytes: 100)
        #expect(decoded != nil)
    }

    @MainActor @Test func aFileLockedAtLaunchIsReadOnReturn() async throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-automix-\(UUID().uuidString)")
        let store = FileStore(directory: directory)
        var memory = AutomixMemory()
        _ = memory.keep(AutomixAnalyses(), for: "song-251", bytes: 100)
        store.save(memory, to: .automix)
        #expect(store.load(AutomixMemory.self, from: .automix) != nil)
        let path = directory.appending(path: "automix.json").path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        let rig = await started(Rig(store: store))
        #expect(rig.player.automix == nil, "still locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        await rig.player.loadAutomix()
        let kept = rig.player.automix?.analyses(for: "song-251", bytes: 100)
        #expect(kept != nil)
    }

    @Test func mergesPartialWindowsInsteadOfOverwriting() throws {
        var memory = AutomixMemory()
        let meter = Automix.Meter(rate: 48_000, frames: 0)
        let tailAnalysis = meter.analysis(frames: 0, seed: nil, voice: .unsung, tone: nil)
        let introAnalysis = meter.analysis(frames: 0, seed: nil, voice: .sung(first: 1_000, last: 2_000), tone: nil)

        var tailOnly = AutomixAnalyses()
        tailOnly.tail = .init(end: 96_000, analysis: tailAnalysis)
        tailOnly.mark(.tail, modelled: true)
        let keptTail = memory.keep(tailOnly, for: "song-1", bytes: 100)
        #expect(keptTail)

        var introOnly = AutomixAnalyses()
        introOnly.intro = introAnalysis
        introOnly.mark(.intro, modelled: false)
        let keptIntro = memory.keep(introOnly, for: "song-1", bytes: 100)
        #expect(keptIntro)

        let mergedValue = memory.analyses(for: "song-1", bytes: 100)
        let merged = try #require(mergedValue)
        #expect(merged.tail == tailOnly.tail, "tail kept when intro is saved later")
        #expect(merged.intro == introOnly.intro, "intro added alongside tail")
        #expect(merged.predicted(.tail), "tail's modelled flag kept")
        #expect(!merged.predicted(.intro), "intro's unmodelled flag kept")

        let repeated = memory.keep(introOnly, for: "song-1", bytes: 100)
        #expect(!repeated, "merging the same window again needs no disk write")

        // A different byte length means a re-encode and replaces rather than merges
        let keptReplaced = memory.keep(introOnly, for: "song-1", bytes: 200)
        #expect(keptReplaced)
        let replacedValue = memory.analyses(for: "song-1", bytes: 200)
        let replaced = try #require(replacedValue)
        #expect(replaced.tail == nil && replaced.intro == introOnly.intro)
    }
}
