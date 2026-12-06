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
}
