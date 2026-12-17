import Foundation
import Testing
@testable import YTMAudio

/// Windows' stereo.rs tests, but for its mono device, which the sound unit never has.
struct StereoTests {
    /// A second of the same frame, settled past any ramp; the last frame out.
    private func run(_ stereo: inout Stereo, _ frame: (Float, Float)) -> [Float] {
        var (left, right) = ([Float](repeating: frame.0, count: 48_000), [Float](repeating: frame.1, count: 48_000))
        Fixtures.stereo(&left, &right) { stereo.process($0, $1, rate: 48_000) }
        return [left[47_999], right[47_999]]
    }

    @Test func idleLeavesSamplesAlone() {
        let music = (0..<480).map { Float(sin(Double($0) * 0.37)) }
        var (left, right) = (music, music.reversed() as [Float])
        var stereo = Stereo()
        Fixtures.stereo(&left, &right) { stereo.process($0, $1, rate: 48_000) }
        #expect(left == music && right == music.reversed())
    }

    @Test func monoSumsTheSides() {
        var stereo = Stereo()
        stereo.mono = true
        #expect(run(&stereo, (0.5, 0.25)) == [0.375, 0.375])
    }

    @Test func balanceMovesTheSoundAndKeepsItsPower() {
        let root2 = Float(2).squareRoot()
        let ends: [(Float, [Float])] = [(0, [1, 1]), (-1, [root2, 0]), (1, [0, root2])]
        for (balance, gains) in ends {
            let sides = Stereo.sides(balance)
            #expect([sides.left, sides.right] == gains, "exact at the centre and either end, \(balance)")
        }
        for balance: Float in [-0.75, -0.25, 0.5, 0.9] {
            var stereo = Stereo()
            stereo.balance = balance
            let gains = run(&stereo, (1, 1))
            #expect(abs(gains[0] * gains[0] + gains[1] * gains[1] - 2) < 1e-5, "\(balance): \(gains)")
            #expect((gains[0] < gains[1]) == (balance > 0), "\(balance): \(gains)")
        }
    }

    @Test func crossfeedKeepsTheCentreAndLeaksTheSides() {
        var stereo = Stereo()
        stereo.crossfeed = 0.373_3
        let centre = run(&stereo, (0.5, 0.5))
        #expect(abs(centre[0] - 0.5) < 1e-6 && abs(centre[1] - 0.5) < 1e-6, "\(centre)")

        // A steady sound on the left alone is low enough to be fed across, at each strength's level.
        for (crossfeed, db): (Float, Float) in [(0.250_9, -9.5), (0.414_5, -3), (0.373_3, -4.5)] {
            stereo.crossfeed = crossfeed
            let side = run(&stereo, (0.5, 0))
            let feed = 20 * log10(side[1] / side[0])
            #expect(abs(feed - db) < 0.05, "\(crossfeed): \(feed) dB")
        }

        // Highs stay where they are.
        var left = (0..<9_600).map { Float($0 % 2 == 0 ? 0.5 : -0.5) }
        var right = [Float](repeating: 0, count: 9_600)
        Fixtures.stereo(&left, &right) { stereo.process($0, $1, rate: 48_000) }
        let (highs, leaked) = (left[4_800...].map(abs).max() ?? 0, right[4_800...].map(abs).max() ?? 1)
        #expect(highs > 0.45 && leaked < 0.05, "\(highs) \(leaked)")
    }

    @Test func wideningKeepsTheCentreAndTheLowsAndSpreadsTheHighs() {
        var stereo = Stereo()
        stereo.widen = true
        let centre = run(&stereo, (0.5, 0.5))
        #expect(abs(centre[0] - 0.5) < 1e-6 && abs(centre[1] - 0.5) < 1e-6, "\(centre)")
        let lows = run(&stereo, (0.5, 0))
        #expect(abs(lows[0] - 0.5) < 1e-4 && abs(lows[1]) < 1e-4, "\(lows)")

        // A high on the left alone is pushed out, the right taking its opposite, their sum kept.
        var left = (0..<9_600).map { Float($0 % 2 == 0 ? 0.5 : -0.5) }
        var right = [Float](repeating: 0, count: 9_600)
        let sums = left
        Fixtures.stereo(&left, &right) { stereo.process($0, $1, rate: 48_000) }
        let (wide, opposite) = (left[4_800...].map(abs).max() ?? 0, right[4_800...].map(abs).max() ?? 0)
        #expect(wide > 0.6 && opposite > 0.1, "\(wide) \(opposite)")
        #expect(zip(sums, zip(left, right)).allSatisfy { abs($0 - $1.0 - $1.1) < 1e-6 })
    }

    @Test func turningOnRampsAndOffPassesThroughAgain() {
        var stereo = Stereo()
        stereo.mono = true
        var (left, right) = ([Float](repeating: 1, count: 4_800), [Float](repeating: 0, count: 4_800))
        Fixtures.stereo(&left, &right) { stereo.process($0, $1, rate: 48_000) }
        let largest = zip(left, left.dropFirst()).map { abs($1 - $0) }.max() ?? 1
        #expect(largest < 0.001, "no step")
        #expect(left[0] == 1 - 0.5 / 2_400, "a frame's step in")
        #expect(left[4_799] == 0.5 && right[4_799] == 0.5, "all the way in after 50 ms")

        stereo.mono = false
        _ = run(&stereo, (0.5, 0))
        let music: ([Float], [Float]) = ([0.3, 0.1], [-0.7, 0.9])
        (left, right) = music
        Fixtures.stereo(&left, &right) { stereo.process($0, $1, rate: 48_000) }
        #expect(left == music.0 && right == music.1, "idle again once ramped out")
    }

    @Test func monoFastPathWithCrossfeedAndWideningStillSumsTheSidesAndSettlesOnSilence() {
        var stereo = Stereo()
        stereo.crossfeed = 0.373_3
        stereo.widen = true
        stereo.mono = true
        let settled = run(&stereo, (0.6, -0.2))
        #expect(abs(settled[0] - 0.2) < 1e-6 && abs(settled[1] - 0.2) < 1e-6)
        #expect(stereo.settledOnSilence, "lows stay zero on the mono fast path")

        stereo.balance = -1
        let panned = run(&stereo, (0.6, -0.2))
        let root2 = Float(2).squareRoot()
        #expect(abs(panned[0] - 0.2 * root2) < 1e-6 && panned[1] == 0)
    }
}
