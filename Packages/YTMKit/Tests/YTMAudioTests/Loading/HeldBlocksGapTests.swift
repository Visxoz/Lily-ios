import Testing
@testable import YTMAudio

struct HeldBlocksGapTests {
    private let megabyte = HeldBlocks.length

    @Test func endsAGapAtTheNextBlockHoldingAnything() {
        var held = HeldBlocks(total: 6 * megabyte + 100)
        #expect(held.gapEnd(from: 0) == held.total, "nothing held")
        held.put(at: 0, count: megabyte)
        held.put(at: 5 * megabyte, count: megabyte + 100)
        #expect(held.gapEnd(from: megabyte) == 5 * megabyte)
        #expect(held.gapEnd(from: 4 * megabyte + 5) == 5 * megabyte)
        #expect(held.gapEnd(from: 10) == 5 * megabyte, "from inside a held block")
        held.put(at: 3 * megabyte, count: 10)
        #expect(held.gapEnd(from: megabyte + 10) == 3 * megabyte, "a block holding only its start counts")
        #expect(held.gapEnd(from: 3 * megabyte + 10) == 5 * megabyte, "from the end of a part-held block")
    }

    @Test func endsAtTheLastBlockOrTheFile() {
        var held = HeldBlocks(total: 2 * megabyte + 100)
        held.put(at: 2 * megabyte, count: 100)
        #expect(held.gapEnd(from: 0) == 2 * megabyte)
        #expect(held.gapEnd(from: 2 * megabyte + 50) == held.total, "no block after the last")
    }
}
