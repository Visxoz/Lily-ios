import Testing
@testable import YTMAudio

struct SungMeterTests {
    private let frames = 480_000

    private func voice(_ scores: [Double]) -> Automix.Voice? {
        let windows = scores.enumerated().map { (Double($0 * 24_000), Double($0 * 24_000 + 48_000), $1) }
        return SungMeter.voice(windows, frames: frames)
    }

    @Test func boundsTheSingingByItsLikelyWindowsOnceOneIsSure() {
        #expect(voice([0.01, 0.15, 0.1, 0.3, 0.15, 0.02]) == .sung(first: 24_000, last: 144_000))
    }

    @Test func clipsTheSingingToTheFramesFed() {
        let end = Double(frames)
        let windows: [SungMeter.Window] = [(-12_000, 36_000, 0.4), (end - 24_000, end + 24_000, 0.2)]
        #expect(SungMeter.voice(windows, frames: frames) == .sung(first: 0, last: end))
    }

    @Test func hearsNoVoiceWhenEveryWindowIsClear() {
        #expect(voice([0.01, 0.149, 0.02]) == .unsung)
    }

    @Test func leavesTheVoiceUnknownWhenNoWindowIsSureOrThereAreNone() {
        #expect(voice([0.01, 0.2, 0.29]) == nil)
        #expect(voice([]) == nil)
    }

    @Test func hearsNoVoiceInNoise() throws {
        let meter = try #require(SungMeter(rate: Fixtures.rate))
        let noise = Fixtures.noise(frames: 10 * Int(Fixtures.rate), seed: 7)
        Fixtures.feed(noise, piece: 20_000) { meter.add(mono: $0, count: $1) }
        #expect(meter.voice(within: noise.count) == .unsung)
        // Each 1 s window half a second on, all in before the voice is read
        #expect(abs(meter.windows.count - 19) <= 1, "\(meter.windows.count) windows")
    }

    @Test func ignoresWindowsPastTheFramesFed() {
        let end = Double(frames)
        let windows: [SungMeter.Window] = [(0, 48_000, 0.02), (end, end + 48_000, 0.9), (end + 24_000, end + 72_000, 0.8)]
        #expect(SungMeter.voice(windows, frames: frames) == .unsung)
    }
}
