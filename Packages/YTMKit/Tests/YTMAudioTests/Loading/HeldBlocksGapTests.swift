import Testing
@testable import YTMAudio

struct HeldBlocksGapTests {
    private let megabyte = StreamLoader.rangeLength

    @Test func endsAGapAtTheNextByteHeld() {
        var held = HeldBlocks(total: 6 * megabyte + 100)
        #expect(held.gapEnd(from: 0) == held.total, "nothing held")
        held.put(at: 0, count: megabyte)
        held.put(at: 5 * megabyte, count: megabyte + 100)
        #expect(held.gapEnd(from: megabyte) == 5 * megabyte)
        #expect(held.gapEnd(from: 4 * megabyte + 5) == 5 * megabyte)
        #expect(held.gapEnd(from: 10) == 5 * megabyte, "from inside held bytes")
        held.put(at: 3 * megabyte, count: 10)
        #expect(held.gapEnd(from: megabyte + 10) == 3 * megabyte, "however few")
        #expect(held.gapEnd(from: 3 * megabyte + 10) == 5 * megabyte, "on from their end")
        held.put(at: 3 * megabyte + 500, count: 10)
        #expect(held.gapEnd(from: 3 * megabyte + 10) == 3 * megabyte + 500, "in the same megabyte")
    }

    @Test func endsAtTheFileWithNothingHeldAfter() {
        var held = HeldBlocks(total: 2 * megabyte + 100)
        held.put(at: 2 * megabyte, count: 50)
        #expect(held.gapEnd(from: 0) == 2 * megabyte)
        #expect(held.gapEnd(from: 2 * megabyte + 50) == held.total)
        #expect(HeldBlocks(total: 0).gapEnd(from: 10) == .max, "a length still unknown")
    }
}
