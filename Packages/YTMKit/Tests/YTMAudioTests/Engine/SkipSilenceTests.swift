import Foundation
import Testing
@testable import YTMAudio

/// Skipping silence at songs' edges, gaplessly
struct SkipSilenceTests {
    private static let gap = [Float](repeating: 0, count: 24_000)
    /// Longer than the engine schedules ahead, so its end is known before it plays, with a quiet gap inside
    private static let one = Fixtures.signal(frames: 120_000, silence: 9_600) + gap + Fixtures.signal(frames: 108_000) + gap
    private static let two = Fixtures.signal(frames: 48_000, silence: 4_800).map { -$0 }

    private static func sounding(_ samples: [Float]) -> Range<Int> {
        let first = samples.firstIndex { abs($0) >= Crossfade.silence } ?? 0
        let last = samples.lastIndex { abs($0) >= Crossfade.silence } ?? 0
        return first..<last + 1
    }

    /// Plays one into two gaplessly with skipping silence on
    private func playing(_ files: [String: Data]) throws -> OfflinePlayback {
        let playback = OfflinePlayback(files: files)
        let (one, two) = (try AudioItem.fixture("one", in: files), try AudioItem.fixture("two", in: files))
        playback.engine.send { $0.skipSilence = true }
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .gapless, session: 1) }
        return playback
    }

    @Test func cutsBothEdgesKeepingTheGapInside() async throws {
        let files = ["one": try Fixtures.opusWebM(Self.one), "two": try Fixtures.opusWebM(Self.two)]
        let decodedOne = try DecodableFile("one", in: files).decode()
        let decodedTwo = try DecodableFile("two", in: files).decode()
        let (first, second) = (Self.sounding(decodedOne), Self.sounding(decodedTwo))
        let playback = try playing(files)
        let start = await playback.heard(seconds: 0.5)
        let position = await playback.pinnedPosition()
        #expect(abs(position * Fixtures.rate - Double(first.lowerBound + start.count + playback.held)) < 1_024, "the clock counts from the first sound")
        let output = start + (await playback.render(seconds: 6))
        let join = first.count
        #expect(largestError(output[480..<join], decodedOne[(first.lowerBound + 480)..<first.upperBound]) < 1e-6, "from the first sound to the last, gap and all")
        #expect(largestError(output[join..<join + second.count], decodedTwo[second]) < 1e-6, "the next from its first sound")
        #expect(output[(join + second.count)...].allSatisfy { $0 == 0 }, "nothing after the last sound")
        #expect(playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two"), .finished])
    }

    @Test func playsAnAllSilentItemRatherThanFailIt() async throws {
        let files = ["one": try Fixtures.opusWebM(Self.two), "two": try Fixtures.opusWebM([Float](repeating: 0, count: 96_000))]
        let playback = try playing(files)
        _ = await playback.render(seconds: 4)
        #expect(playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two"), .finished])
    }

    @Test func leavesASongStartedPartWayAlone() async throws {
        let (playback, file, item) = try OfflinePlayback.single(Fixtures.signal(frames: 240_000, silence: 9_600))
        playback.engine.send { $0.skipSilence = true }
        // Inside the leading silence, but not its start
        playback.engine.send { $0.play(item, from: 0.1, paused: false, session: 1) }
        let output = await playback.heard(seconds: 0.5)
        let decoded = try DecodableFile(file).decode(from: 4_800)
        #expect(largestError(output[480...], decoded[480...]) < 1e-6, "played from where it was asked")
    }
}
