import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct PlayerSegmentsTests {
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
}
