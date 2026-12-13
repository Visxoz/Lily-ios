import Testing
@testable import YTMAudio

struct PauseFadeTests {
    /// A rate whose steps are exact in binary, half the fade a call.
    private static let rate = 40_960.0
    private static let half = 4_096

    private func faded(_ fade: inout PauseFade) -> [Float] {
        var samples = [Float](repeating: 1, count: Self.half)
        Fixtures.mono(&samples) { fade.process($0, $1, rate: Self.rate) }
        return samples
    }

    @Test func pausingAndPlayingFadeOverAMoment() {
        var fade = PauseFade()
        fade.target = 0
        var out = faded(&fade)
        #expect(out[0] < 1 && out[0] > 0.999, "\(out[0])")
        #expect(out[Self.half - 1] == 0.25, "half way, squared")
        #expect(faded(&fade).last == 0, "out")
        #expect(faded(&fade).allSatisfy { $0 == 0 }, "then silent")

        fade.target = 1
        out = faded(&fade)
        #expect(out[0] > 0 && out[0] < 1e-6, "from nothing")
        #expect(out[Self.half - 1] == 0.25, "fading in")
        #expect(faded(&fade).last == 1, "all the way")
        #expect(faded(&fade).allSatisfy { $0 == 1 }, "then untouched")
    }

    @Test func settlesOnTheLevelItselfThenPausesFromIt() {
        var fade = PauseFade()
        fade.target = Float(0.25).squareRoot()
        _ = faded(&fade)
        #expect(faded(&fade).allSatisfy { $0 == 0.25 }, "the level, not its square")
        fade.target = 0
        let out = faded(&fade)
        #expect(zip(out, out.dropFirst()).allSatisfy { $1 < $0 } && out.last == 0, "down from it, in half the fade")
    }
}
