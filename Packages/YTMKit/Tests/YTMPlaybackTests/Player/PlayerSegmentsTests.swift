import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct PlayerSegmentsTests {
    @Test func aShiftedBufferOrAStallCantDelayTheNextSkip() async throws {
        let rig = await started()
        rig.music.set { $0.segments["v"] = [SkipSegment(category: .musicOfftopic, start: 100, end: 110, length: nil)] }
        await rig.play([song("v", video: true)])
        await rig.tick(at: 95)
        #expect(rig.player.skipping.timer == nil)
        await rig.tick(at: 98.6)
        let first = try #require(rig.player.skipping.timer)
        rig.player.handle(.buffering(true))
        #expect(first.isCancelled && rig.player.skipping.timer == nil)
        rig.player.handle(.buffering(false))
        let resumed = try #require(rig.player.skipping.timer)
        rig.player.setPaused(true)
        #expect(resumed.isCancelled && rig.player.skipping.timer == nil)
        rig.player.setPaused(false)
        #expect(rig.player.skipping.timer != nil)
        await rig.tick(at: 100)
        #expect(rig.audio.seeks == [110])
        #expect(rig.player.skipping.timer == nil)
    }

    @Test func skipsEachPartAsItBeginsAndUndoPlaysIt() async throws {
        let rig = await started()
        rig.music.set {
            $0.segments["v"] = [
                SkipSegment(category: .musicOfftopic, start: 0, end: 20, length: nil),
                SkipSegment(category: .musicOfftopic, start: 100, end: 110, length: nil),
            ]
        }
        var skips = rig.player.segmentSkips.makeAsyncIterator()
        await rig.play([song("v", video: true)])
        await rig.settle()
        #expect(rig.player.segments.count == 2)
        // Checked before each read of the stream, which would wait for ever on a skip that never came
        try #require(rig.audio.seeks == [20], "the opening part skipped once known")
        let opening = await skips.next()
        #expect(opening?.undoable == true)

        await rig.tick(at: 60)
        #expect(rig.audio.seeks == [20], "nothing near")
        await rig.tick(at: 100.5)
        try #require(rig.audio.seeks == [20, 110])
        let skipped = try #require(await skips.next())
        await rig.tick(at: 101)
        #expect(rig.audio.seeks == [20, 110], "a clock still behind the skip skips nothing")

        rig.player.undoSkip(skipped)
        await rig.tick(at: 100.5)
        #expect(rig.audio.seeks == [20, 110, 100], "undone, so it plays on")
    }

    @Test func songsAndSongVersionsAreNeverAsked() async {
        let rig = await started()
        rig.music.set { $0.segments["s"] = [SkipSegment(category: .musicOfftopic, start: 0, end: 20, length: nil)] }
        await rig.play([song("s")])
        await rig.settle()
        #expect(rig.player.segments.isEmpty)
        #expect(rig.audio.seeks.isEmpty)
    }

    @Test func seekingBackSkipsAgain() async {
        let rig = await started()
        rig.music.set { $0.segments["v"] = [SkipSegment(category: .musicOfftopic, start: 0, end: 20, length: nil)] }
        await rig.play([song("v", video: true)])
        await rig.settle()
        #expect(rig.audio.seeks == [20])
        rig.player.seek(to: 0)
        #expect(rig.audio.seeks == [20, 0, 20], "a restart skips the opening again")
    }

    @Test func downloadsNeverCrowdOutStreamedVideos() {
        var memory = SegmentMemory()
        let old = SegmentMemory.Entry(fetched: .distantPast, asked: [.musicOfftopic], segments: [])
        for index in 0..<SegmentMemory.limit { memory.keep(old, for: "d\(index)") { $0.hasPrefix("d") } }
        memory.keep(old, for: "s0") { $0.hasPrefix("d") }
        let fresh = SegmentMemory.Entry(fetched: .now, asked: [.musicOfftopic], segments: [])
        memory.keep(fresh, for: "s1") { $0.hasPrefix("d") }
        #expect(memory.entries["s1"] != nil && memory.entries["s0"] != nil, "two streamed are well under the limit")

        for index in 2...SegmentMemory.limit { memory.keep(fresh, for: "s\(index)") { $0.hasPrefix("d") } }
        #expect(memory.entries["s0"] == nil, "past the limit the oldest streamed goes")
        #expect(memory.entries.count == 2 * SegmentMemory.limit)
    }

    @Test func missingAnswersUnaskedKindsAndAge() {
        var memory = SegmentMemory()
        memory.keep(.init(fetched: .distantPast, asked: [.musicOfftopic], segments: []), for: "v") { _ in false }
        #expect(memory.missing(for: "v", wanted: [.musicOfftopic], downloaded: false) == [.musicOfftopic], "old")
        #expect(memory.missing(for: "v", wanted: [.musicOfftopic], downloaded: true).isEmpty, "a download's never ages")
        #expect(memory.missing(for: "v", wanted: [.musicOfftopic, .intro], downloaded: true) == [.intro], "only the kind never asked")
        #expect(memory.missing(for: "w", wanted: [.musicOfftopic], downloaded: true) == [.musicOfftopic], "missing")
    }

    @Test func enablingExtraCategoriesFetchesOnlyMissingOnesAndMerges() async {
        let rig = await started()
        rig.settings.value.skipSegments = [.sponsor]
        rig.player.apply(rig.settings.value)
        rig.music.set {
            $0.segments["e"] = [
                SkipSegment(category: .sponsor, start: 0, end: 15, length: nil),
                SkipSegment(category: .intro, start: 40, end: 50, length: nil),
            ]
        }
        await rig.play([Track(id: "e", title: "Episode", duration: 300, episode: "show")])
        await rig.settle()
        #expect(rig.music.state.withLock(\.segmentCalls).map(\.categories) == [[.sponsor]])
        #expect(rig.player.segments.map(\.category) == [.sponsor])

        rig.settings.value.skipSegments.insert(.intro)
        rig.player.apply(rig.settings.value)
        await rig.settle()
        let asked = rig.music.state.withLock(\.segmentCalls).map(\.categories)
        #expect(asked == [[.sponsor], [.intro]], "only the newly enabled category is requested")
        #expect(rig.player.segments.map(\.category) == [.sponsor, .intro], "merged with cached segments")
    }

    @Test func incrementalMergeAndPersistedUnsortedSegmentsStaySortedBeforeJoining() async {
        let rig = await started()
        rig.settings.value.skipSegments = [.outro]
        rig.player.apply(rig.settings.value)
        rig.music.set {
            $0.segments["e"] = [
                SkipSegment(category: .intro, start: 5, end: 15, length: nil),
                SkipSegment(category: .outro, start: 180, end: 200, length: nil),
            ]
        }
        await rig.play([Track(id: "e", title: "Episode", duration: 300, episode: "show")])
        await rig.settle()
        #expect(rig.player.segments.map(\.start) == [180])

        // Earlier category fetched second must sort before the later cached one
        rig.settings.value.skipSegments.insert(.intro)
        rig.player.apply(rig.settings.value)
        await rig.settle()
        #expect(rig.player.skipping.memory.entries["e"]?.segments.map(\.start) == [5, 180])
        #expect(rig.player.segments.map(\.start) == [5, 180])
        #expect(rig.player.segments.map(\.end) == [15, 200], "earlier segment not collapsed into later one")

        // Already-persisted unsorted entries recover cleanly when displayed
        rig.player.skipping.memory.entries["e"] = SegmentMemory.Entry(
            fetched: .now, asked: [.intro, .outro],
            segments: [
                SkipSegment(category: .outro, start: 180, end: 200, length: nil),
                SkipSegment(category: .intro, start: 5, end: 15, length: nil),
            ]
        )
        rig.player.showSegments()
        #expect(rig.player.segments.map(\.start) == [5, 180])
        #expect(rig.player.segments.map(\.end) == [15, 200])
    }

    @Test func partsAreNotSkippedWhileLooping() async {
        let rig = await started()
        rig.music.set { $0.segments["v"] = [SkipSegment(category: .musicOfftopic, start: 100, end: 110, length: nil)] }
        await rig.play([song("v", video: true)])
        await rig.settle()
        rig.player.setLoop(start: 90, end: 120)
        await rig.tick(at: 100.5)
        #expect(rig.audio.seeks.isEmpty, "the loop runs over the part")
        rig.player.setLoop(start: nil, end: nil)
        #expect(rig.audio.seeks == [110], "cleared, the part is skipped again")
        #expect(rig.audio.loops == [90...120, nil])
    }

    @Test func aLoopNeedsAnEndAndTwoSeconds() async {
        let rig = await started()
        await rig.play(songs("a"))
        var toasts = rig.player.toasts.makeAsyncIterator()
        rig.player.setLoop(start: 10, end: 11)
        #expect(rig.player.loop == nil && rig.audio.loops.isEmpty, "too short")
        #expect(await toasts.next() == "A loop's end needs to be at least 2 seconds after its start")
        rig.player.setLoop(start: 10, end: nil)
        #expect(rig.player.loopStart == 10 && rig.player.loop == nil, "a start alone doesn't lap")
        rig.player.setLoop(start: nil, end: 2)
        #expect(rig.player.loop == 0...2, "with no start it laps from the song's")
    }

    @Test func aLoopTheEngineDropsIsCleared() async {
        let rig = await started()
        await rig.play(songs("a"))
        rig.player.setLoop(start: 10, end: 30)
        rig.player.handle(.loopDropped(5...30))
        #expect(rig.player.loop == 10...30, "one set since stays")
        rig.player.handle(.loopDropped(10...30))
        #expect(rig.player.loop == nil && rig.player.loopStart == nil)
    }

    @Test func aNewSongClearsTheLoopAndAReloadSendsItAgain() async throws {
        let rig = await started()
        await rig.play(songs("a", "b"))
        rig.player.setLoop(start: 10, end: 30)
        rig.audio.currentTime = 1
        rig.player.previous()
        await rig.settle()
        try #require(rig.audio.played.count == 2, "a restart this early loads the song again")
        #expect(rig.audio.loops == [10...30, 10...30], "the load dropped the engine's")
        #expect(rig.player.loop == 10...30)
        rig.player.next()
        await rig.settle()
        #expect(rig.player.loop == nil && rig.player.loopStart == nil)
    }

    @Test func rapidSkippingCancelsStaleSegmentFetchesWhileKeepingDownloads() async throws {
        let rig = await started()
        let v1 = song("v1", video: true)
        let v2 = song("v2", video: true)
        let v3 = song("v3", video: true)
        await rig.play([v1, v2, v3])
        // Simulate an in-flight SponsorBlock fetch for v1 and for a downloaded video
        let staleFetch = Task { _ = try? await Task.sleep(for: .seconds(30)) }
        let downloadFetch = Task { _ = try? await Task.sleep(for: .seconds(30)) }
        rig.player.downloads.index.songs["dl"] = DownloadedSong(
            track: song("dl", video: true), stream: FakeMusic.stream("dl"), added: .now
        )
        rig.player.skipping.asking["v1"] = staleFetch
        rig.player.skipping.asking["dl"] = downloadFetch

        rig.player.next()
        #expect(staleFetch.isCancelled)
        #expect(rig.player.skipping.asking["v1"] == nil)
        #expect(!downloadFetch.isCancelled)
        #expect(rig.player.skipping.asking["dl"] != nil)

        downloadFetch.cancel()
        rig.player.skipping.asking.removeValue(forKey: "dl")
    }
}
