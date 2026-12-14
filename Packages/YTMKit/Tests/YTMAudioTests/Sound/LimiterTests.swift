import Foundation
import Testing
@testable import YTMAudio

struct LimiterTests {
    private static let rate = 48_000.0

    private func limiter() -> Limiter {
        var limiter = Limiter()
        limiter.prepare(rate: Self.rate)
        return limiter
    }

    @Test func delaysQuietMusicByAConstantAndLeavesItAlone() {
        var limiter = limiter()
        defer { limiter.deallocate() }
        let held = Limiter.delay(rate: Self.rate)
        #expect(held == 95, "2 ms at 48 kHz")
        let music = (0..<9_600).map { Float(sin(Double($0) * 0.3) * 0.8) }
        var (left, right) = (Array(music[..<4_800]), Array(music[4_800...]))
        Fixtures.stereo(&left, &right) { limiter.process($0, $1) }
        #expect(left[..<held].allSatisfy { $0 == 0 } && right[..<held].allSatisfy { $0 == 0 })
        #expect(left[held...] == music[..<(4_800 - held)] && right[held...] == music[4_800..<(9_600 - held)])
        (left, right) = ([Float](repeating: 0, count: held), [Float](repeating: 0, count: held))
        Fixtures.stereo(&left, &right) { limiter.process($0, $1) }
        #expect(left[...] == music[(4_800 - held)..<4_800] && right[...] == music[(9_600 - held)...], "the tail comes out")
    }

    @Test func easesDownBeforeAPeakAndHoldsTheCeiling() {
        var limiter = limiter()
        defer { limiter.deallocate() }
        let held = Limiter.delay(rate: Self.rate)
        var samples = [Float](repeating: 0.5, count: 4_800)
        samples[2_000] = 4
        var out = samples + [Float](repeating: 0, count: held)
        Fixtures.mono(&out) { limiter.process($0, $1) }
        out.removeFirst(held)
        #expect(out.allSatisfy { abs($0) <= Limiter.ceiling + 1e-6 })
        #expect(abs(out[2_000] - Limiter.ceiling) < 1e-4, "\(out[2_000])")
        // Gently down over the lookahead, no step.
        #expect(maxStep(out[1_900..<2_000]) < 0.01)
        #expect(out[1_904] == 0.5, "untouched until the lookahead")
        #expect(out[1_905] < 0.5 && out[1_905] > 0.49)
    }

    @Test func letsGoInAboutATenthOfASecondAndRestsBitExact() {
        var limiter = limiter()
        defer { limiter.deallocate() }
        let loud = (0..<9_600).map { Float(sin(Double($0) * 0.3) * 4) }
        var (left, right) = (stride(from: 0, to: loud.count, by: 2).map { loud[$0] }, stride(from: 1, to: loud.count, by: 2).map { loud[$0] })
        Fixtures.stereo(&left, &right) { limiter.process($0, $1) }
        #expect((left + right).allSatisfy { abs($0) <= 1 })
        #expect((left + right).contains { abs($0) > Limiter.ceiling * 0.99 }, "reaching the ceiling")
        (left, right) = ([Float](repeating: 0.5, count: 48_000), [Float](repeating: 0.5, count: 48_000))
        Fixtures.stereo(&left, &right) { limiter.process($0, $1) }
        #expect(left[14_400] > 0.47, "300 ms on, nearly all the way back: \(left[14_400])")
        #expect(left.last?.bitPattern == Float(0.5).bitPattern && right.last?.bitPattern == Float(0.5).bitPattern)
        #expect(limiter.sincePeak > Limiter.delay(rate: Self.rate), "idle again")
        #expect(limiter.sum == Double(Limiter.delay(rate: Self.rate) + 1))
    }

    @Test func unpreparedPassesThrough() {
        var limiter = Limiter()
        var (left, right): ([Float], [Float]) = ([2, 0.25], [-0.5, 3])
        Fixtures.stereo(&left, &right) { limiter.process($0, $1) }
        #expect(left == [2, 0.25] && right == [-0.5, 3])
    }

    @Test func aCutFadesOutWhatItHeldThenStartsAfresh() {
        var limiter = limiter()
        defer { limiter.deallocate() }
        let held = Limiter.delay(rate: Self.rate)
        var loud = [Float](repeating: 4, count: 200)
        Fixtures.mono(&loud) { limiter.process($0, $1) }
        var music = [Float](repeating: 0.5, count: 400)
        Fixtures.mono(&music) { limiter.process($0, $1) }
        let last = music[399]
        limiter.cut()
        var after = [Float](repeating: 0.5, count: 400)
        Fixtures.mono(&after) { limiter.process($0, $1) }
        #expect(after[0] < last && after[0] > last * 0.9, "on from where it was")
        #expect(zip(after[..<held], after[1..<held]).allSatisfy { $1 < $0 }, "fading out")
        #expect(after[held - 1] < 0.01)
        #expect(after[held...].allSatisfy { $0 == 0.5 }, "then the new sound, from no limiting")
    }

    @Test func appliesEachTracksLoudness() {
        func near(_ a: Float, _ b: Float) -> Bool { abs(a - b) < 0.001 }
        func gain(_ db: Float) -> Float { pow(10, -db / 20) }
        func normal(_ db: Float) -> Float { PlaybackEngine.normalised(gain(db), by: 1) }
        func quiet(_ db: Float) -> Float { PlaybackEngine.normalised(gain(db), by: 0.5) }
        #expect(normal(0) == 1, "unmeasured, taken as at the reference")
        #expect(near(normal(6), 0.501), "loud tracks turned down")
        #expect(near(normal(-3), 1.413), "quiet ones turned up")
        #expect(near(normal(-5), 1.778), "by up to 6 dB")
        #expect(normal(-20) == PlaybackEngine.maxBoost, "but only so far")
        #expect(quiet(0) == 0.5)
        #expect(near(quiet(6), 0.251), "6 dB under Normal")
        #expect(near(quiet(-9), 1.409))
        #expect(quiet(-20) == PlaybackEngine.maxBoost)
        #expect(PlaybackEngine.normalised(gain(6), by: nil) == 1)
    }

    @Test func quietDelayPathStaysExactAcrossNonZeroRingPositionsAndBlockSizes() {
        var limiter = limiter()
        defer { limiter.deallocate() }
        let held = Limiter.delay(rate: Self.rate)
        // Uneven chunk sizes exercise frames < held (wrapping ringAt), frames == held, frames > held with non-zero ringAt, and 4096-frame blocks
        let sizes = [30, 512, held, 70, 60, 4_096, 17, 1_024, held]
        let total = sizes.reduce(0, +)
        let inputL = (0..<total).map { Float(sin(Double($0) * 0.17) * 0.6) }
        let inputR = (0..<total).map { Float(cos(Double($0) * 0.23) * 0.6) }
        var outL: [Float] = []
        var outR: [Float] = []
        var cursor = 0
        for size in sizes {
            var l = Array(inputL[cursor..<(cursor + size)])
            var r = Array(inputR[cursor..<(cursor + size)])
            Fixtures.stereo(&l, &r) { limiter.process($0, $1) }
            outL += l
            outR += r
            cursor += size
        }
        #expect(outL[..<held].allSatisfy { $0 == 0 } && outR[..<held].allSatisfy { $0 == 0 })
        #expect(outL[held...] == inputL[..<(total - held)])
        #expect(outR[held...] == inputR[..<(total - held)])
    }
}
