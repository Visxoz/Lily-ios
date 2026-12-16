import Testing
@testable import YTMAudio

struct HeldBlocksTests {
    private let megabyte = HeldBlocks.length

    private func fill(_ held: inout HeldBlocks, _ block: Int64) {
        let length = min(held.total - block * megabyte, megabyte)
        let start = block * megabyte
        let next = held.runEnd(from: start)
        if next < start + length { held.put(at: next, count: start + length - next) }
    }

    @Test func fetchesASeekFirstThenFillsTheGaps() {
        var held = HeldBlocks(total: 5 * megabyte + 100)
        held.put(at: 0, count: 64 << 10)
        #expect(held.nextRange(readingAt: 0) == 64 << 10, "on from the head")
        let seek = 3 * megabyte + 10
        #expect(held.nextRange(readingAt: seek) == 3 * megabyte, "the seek's block first")
        held.put(at: 3 * megabyte, count: 1_000)
        #expect(held.nextRange(readingAt: seek) == 3 * megabyte + 1_000, "then the rest of it")
        fill(&held, 3)
        fill(&held, 4)
        #expect(held.nextRange(readingAt: seek) == 5 * megabyte, "on to the end")
        fill(&held, 5)
        #expect(held.nextRange(readingAt: seek) == 64 << 10, "then the gap before")
        #expect(held.runEnd(from: seek) == held.total)
        #expect(held.runEnd(from: megabyte) == megabyte, "nothing held there")
        #expect(held.runEnd(from: 0) == 64 << 10, "the bytes from the start stop at the gap")
        for block in 0..<3 {
            fill(&held, Int64(block))
        }
        #expect(held.nextRange(readingAt: seek) == nil)
        #expect(held.runEnd(from: 0) == held.total, "all of it")
    }

    @Test func aStreamOfUnknownLengthRunsOnAcrossBlocks() {
        var held = HeldBlocks(total: 0)
        held.put(at: 0, count: megabyte + 5)
        #expect(held.runEnd(from: megabyte) == megabyte + 5)
        #expect(held.nextRange(readingAt: 3 * megabyte) == megabyte + 5, "only ever on from the start")
        let next = (megabyte + 5)..<(2 * megabyte)
        #expect(held.nextRange(readingAt: 3 * megabyte, afterFilling: next) == next.upperBound)
        #expect(held.nextRange(readingAt: 0, afterFilling: (2 * megabyte)..<(3 * megabyte)) == next.lowerBound)
    }

    @Test func predictsCompletionWhenARequestStartsInsideThePrefix() {
        var held = HeldBlocks(total: 3 * megabyte)
        fill(&held, 0)
        fill(&held, 2)
        #expect(held.nextRange(readingAt: 0, afterFilling: 0..<(2 * megabyte)) == nil)
        #expect(held.nextRange(readingAt: 0) == megabyte, "prediction leaves the gap untouched")
    }

    @Test func longFileSoughtPastItsStartFetchesThePrefixOnceTheTailIsHeld() {
        var long = HeldBlocks(total: 14 * megabyte)
        for block in 3..<13 {
            fill(&long, Int64(block))
        }
        #expect(long.nextRange(readingAt: 3 * megabyte) == 13 * megabyte, "the tail first")
        fill(&long, 13)
        #expect(long.nextRange(readingAt: 3 * megabyte) == 0, "then the prefix, so the file completes and is cached")
    }

    @Test func predictsRequestsAcrossPartialBlocksAndSeparateSeekRuns() {
        var held = HeldBlocks(total: 9 * megabyte + 7)
        for block: Int64 in [6, 8, 4, 2, 7, 1, 5, 9, 3, 0] {
            let start = block * megabyte
            let end = min(start + megabyte, held.total)
            let middle = start + (end - start) / 2
            for piece in [start..<middle, middle..<end] {
                var written = held
                written.put(at: piece.lowerBound, count: Int64(piece.count))
                for reader in stride(from: Int64(0), through: held.total, by: Int(megabyte / 2)) {
                    #expect(held.nextRange(readingAt: reader, afterFilling: piece) == written.nextRange(readingAt: reader))
                }
                held = written
            }
        }
        #expect(held.runEnd(from: 1) == held.total)
        #expect(held.nextRange(readingAt: 0) == nil)
    }

    @Test func fileLengthAloneCannotAllocateBlocksOrOverflowTheSearch() {
        var held = HeldBlocks(total: .max)
        let start = Int64.max / megabyte * megabyte
        #expect(held.nextRange(readingAt: .max) == start)
        held.put(at: start, count: held.total - start)
        #expect(held.gapEnd(from: 0) == start)
        #expect(held.runEnd(from: start) == .max)
        #expect(held.nextRange(readingAt: start) == 0)
    }
}
