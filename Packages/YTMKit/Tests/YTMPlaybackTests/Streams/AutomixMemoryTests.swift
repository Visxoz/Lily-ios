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
        var memory = AutomixMemory()
        _ = memory.keep(AutomixAnalyses(), for: "song-251", bytes: 100)
        let (store, unlock) = try lockedStore(memory, in: .automix)
        let rig = Rig(store: store)
        rig.settings.value.automix = true
        _ = await started(rig)
        // Also waits out the read applying the settings starts, which would answer locked after the unlock
        await rig.player.loadAutomix()
        #expect(rig.player.automix == nil, "still locked")
        try unlock()
        await rig.player.loadAutomix()
        let kept = rig.player.automix?.analyses(for: "song-251", bytes: 100)
        #expect(kept != nil)
    }

    @MainActor @Test func isReadOnlyOnceAutomixIsOn() async throws {
        let rig = Rig()
        var memory = AutomixMemory()
        _ = memory.keep(AutomixAnalyses(), for: "song-251", bytes: 100)
        rig.store.save(memory, to: .automix)
        _ = await started(rig)
        // As the app does each time it opens
        await rig.player.loadAutomix()
        #expect(rig.player.automix == nil)
        rig.settings.value.automix = true
        rig.player.apply(rig.settings.value)
        try await waitFor { rig.player.automix != nil }
        let kept = rig.player.automix?.analyses(for: "song-251", bytes: 100)
        #expect(kept != nil)

        let again = Rig(store: rig.store)
        again.settings.value.automix = true
        async let opening: Void = again.player.loadAutomix()
        await again.player.start()
        #expect(again.player.automix != nil, "there before anything resumes on opening")
        await opening
    }

    @MainActor @Test func newSongsAreSavedAloneUntilThereAreMany() async throws {
        let rig = Rig()
        let start = Date.now - 1_000
        var memory = AutomixMemory()
        _ = memory.keep(AutomixAnalyses(), for: "old", bytes: 100, now: start)
        rig.store.save(memory, to: .automix)
        rig.settings.value.automix = true
        _ = await started(rig)
        func reread() async throws -> AutomixMemory { try #require(await PlayerController.readAutomix(rig.store)) }

        let written = rig.store.modifiedAt(.automix)
        var tail = AutomixAnalyses()
        tail.tail = .init(end: 96_000, analysis: Automix.Meter(rate: 48_000, frames: 0).analysis(frames: 0, seed: nil, voice: .unsung, tone: nil))
        rig.player.keepAnalyses(AutomixAnalyses(), for: "new", bytes: 100)
        rig.player.keepAnalyses(tail, for: "old", bytes: 100)
        rig.player.saveAutomix()
        #expect(rig.store.modifiedAt(.automix) == written)
        var saved = try await reread()
        let (new, old) = (saved.analyses(for: "new", bytes: 100), saved.analyses(for: "old", bytes: 100))
        #expect(new != nil)
        #expect(old?.tail == tail.tail, "the later one of the two files")

        let stale = try #require(rig.store.load(AutomixMemory.self, from: .recentAutomix))
        for index in 0..<AutomixMemory.recentLimit { rig.player.keepAnalyses(tail, for: "song-\(index)", bytes: 100) }
        rig.player.keepAnalyses(tail, for: "new", bytes: 100)
        rig.player.saveAutomix()
        #expect(rig.store.modifiedAt(.automix) != written)
        // Left from before the whole file, so it takes nothing back
        rig.store.save(stale, to: .recentAutomix)
        saved = try await reread()
        let (merged, folded) = (saved.analyses(for: "new", bytes: 100), saved.analyses(for: "song-0", bytes: 100))
        #expect(merged?.tail == tail.tail)
        #expect(folded != nil)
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

    @MainActor @Test func showsAutomixAtWorkOnlyWhileOnAndWantedAndForTheSongPlaying() async throws {
        let rig = await started()
        rig.player.showsAutomix = true
        #expect(!rig.audio.reportsAutomix, "Automix is off")
        rig.settings.value.automix = true
        rig.player.apply(rig.settings.value)
        #expect(rig.audio.reportsAutomix)
        await rig.play(songs("a", "b", "c"))
        let first = AutomixState(id: try #require(rig.playing).id, bpm: 120, nextBPM: 126, stage: .waiting)
        rig.player.handle(.automix(first))
        #expect(rig.player.automixState == first)
        await rig.tick(at: 150)
        let next = try #require(rig.audio.next).id
        rig.player.handle(.advanced(id: next))
        #expect(rig.player.automixState == nil, "the last song's word, not this one's")
        #expect(rig.player.outgoing?.id == "a")
        let second = AutomixState(id: next, bpm: 126, nextBPM: nil, stage: .waiting)
        rig.player.handle(.automix(second))
        #expect(rig.player.automixState == second)
        rig.settings.value.automix = false
        rig.player.apply(rig.settings.value)
        rig.player.handle(.automix(second))
        #expect(!rig.audio.reportsAutomix && rig.player.automixState == nil, "one still on its way changes nothing")
        rig.player.next()
        #expect(rig.player.outgoing == nil, "a skip leaves nothing to mix out of")
    }

    @MainActor @Test func tellsTheNextSongAndWhetherItMixes() async throws {
        let rig = await started()
        await rig.play(songs("a", "b"))
        #expect(rig.player.automixNext?.track.id == "b" && rig.player.automixNext?.mixes == false, "Automix is off")
        rig.settings.value.automix = true
        #expect(rig.player.automixNext?.mixes == true)
        rig.player.setSleepTimer(.endOfSong)
        #expect(rig.player.automixNext?.mixes == false, "playback stops first")
        rig.player.setSleepTimer(nil)
        rig.player.setLoop(start: 10, end: 20)
        #expect(rig.player.automixNext?.mixes == false, "a loop never reaches the end")
        rig.player.setLoop(start: nil, end: nil)
        rig.player.removeFromQueue(atOffsets: [1])
        #expect(rig.player.automixNext == nil)
    }
}
