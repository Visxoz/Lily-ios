import Foundation
import Testing
@testable import YTMAudio

/// Offline has no timer, so only `cutSkip` ends a wait early
struct SkipBlendTests {
    private let long = Fixtures.signal(frames: 240_000)

    private func files(two: Data? = nil) throws -> [String: Data] {
        ["one": try Fixtures.opusWebM(long), "two": try two ?? Fixtures.opusWebM(long.map { -$0 })]
    }

    /// Plays one for a second then blends to `name`, `first` and `also` sent in the same turn
    private func skipping(
        to name: String, _ files: [String: Data], source: (any ByteSource)? = nil,
        also: @escaping @Sendable (isolated PlaybackEngine) -> Void = { _ in },
        setUp: @escaping @Sendable (isolated PlaybackEngine) -> Void = { _ in },
        first: @escaping @Sendable (isolated PlaybackEngine) -> Void = { _ in }
    ) async throws -> (playback: OfflinePlayback, before: [Float]) {
        let playback = OfflinePlayback(source: source ?? MemoryByteSource(files: files))
        let (one, next) = (try AudioItem.fixture("one", in: files), try AudioItem.fixture(name, in: files))
        playback.engine.send(setUp)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        let before = await playback.render(seconds: 1)
        playback.engine.send { engine in
            first(engine)
            engine.play(next, from: 0, paused: false, blending: true, session: 2)
            also(engine)
        }
        return (playback, before)
    }

    /// Once every byte is in, the skip has blended or cut
    private func downloaded(_ playback: OfflinePlayback) async {
        let download = await playback.state { $0.producing?.download }
        await download?.value
    }

    private func outgoingLeft(_ playback: OfflinePlayback) async -> Bool {
        await playback.state { engine in
            engine.skippedFrom != nil || engine.fade != nil || engine.scheduled.contains { $0.track.item.id == "one" }
        }
    }

    @Test func blendsOnFromTheLastFrameRenderedIntoTheIncomingFromItsStart() async throws {
        let files = try self.files()
        let (playback, before) = try await skipping(to: "two", files)
        await downloaded(playback)
        let output = await playback.heard(seconds: 1)
        let outgoing = try DecodableFile("one", in: files).decode(from: Int64(before.count))
        let incoming = try DecodableFile("two", in: files).decode()
        let length = Int(PlaybackEngine.skipBlendSeconds * Fixtures.rate)
        let join = Int(PlaybackEngine.joinFadeInSeconds * Fixtures.rate)
        let mixed = Fixtures.wave(length) { frame in
            let angle = Double(frame) / Double(length) * .pi / 2
            let fadeIn = min(Float(frame + 1) / Float(join), 1)
            return (outgoing[frame] * Float(cos(angle)) + incoming[frame] * Float(sin(angle))) * fadeIn
        }
        #expect(largestError(output[0..<length], mixed[...]) < 1e-5, "equal-power curves from the join, faded in over its first 48 frames alone")
        #expect(largestError(output[length..<length + 10_000], incoming[length...]) < 1e-6, "the incoming alone after, from its start")
        #expect(await playback.state { $0.heard?.item.id == "two" && $0.heard?.hasSounded == true })
        #expect(!playback.events.contains(.advanced(id: "two")) && !playback.events.contains(.finished), "a play, not a crossing")
    }

    @Test func aBlendedSeekBlendsWithinTheItemKeepingTheNext() async throws {
        let files = try self.files()
        let playback = OfflinePlayback(source: MemoryByteSource(files: files))
        let (one, two) = (try AudioItem.fixture("one", in: files), try AudioItem.fixture("two", in: files))
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        let before = await playback.render(seconds: 1)
        // Whole in the play cache, as only then does a seek blend
        await downloaded(playback)
        playback.engine.send { engine in
            engine.setNext(two, .gapless, session: 1)
            engine.seek(to: 3, blending: true, session: 1)
        }
        await downloaded(playback)
        let output = await playback.heard(seconds: 1)
        let outgoing = try DecodableFile("one", in: files).decode(from: Int64(before.count))
        let incoming = try DecodableFile("one", in: files).decode(from: 144_000)
        let length = Int(PlaybackEngine.skipBlendSeconds * Fixtures.rate)
        let mixed = Fixtures.wave(length) { frame in
            let angle = Double(frame) / Double(length) * .pi / 2
            return outgoing[frame] * Float(cos(angle)) + incoming[frame] * Float(sin(angle))
        }
        #expect(largestError(output[480..<length], mixed[480...]) < 1e-5, "equal-power curves from where it played into the new place")
        #expect(largestError(output[length..<length + 10_000], incoming[length...]) < 1e-6, "the new place alone after")
        // Scheduled ahead past the end by now, so it may already follow on
        #expect(await playback.state { [$0.next, $0.producing].contains { $0?.item.id == "two" } }, "the next kept")
        #expect(playback.events.filter { $0 == .started(id: "one") }.count == 1 && !playback.events.contains(.advanced(id: "one")), "announced as nothing new")
    }

    @Test func cutsToAnItemOfAnotherRate() async throws {
        let files = try self.files(two: Fixtures.aacMP4(Fixtures.signal(frames: 88_200)))
        let (playback, _) = try await skipping(to: "two", files)
        await downloaded(playback)
        #expect(!(await outgoingLeft(playback)))
    }

    @Test func playsOnWhileTheIncomingOpensThenCutsOnceItTakesTooLong() async throws {
        let files = try self.files(two: Fixtures.opusWebM(long))
        let source = StallingByteSource(files: files, stalling: "two", after: 1)
        let (playback, before) = try await skipping(to: "two", files, source: source)
        let output = await playback.heard(seconds: 0.1)
        let outgoing = try DecodableFile("one", in: files).decode()
        #expect(largestError(output[...], outgoing[before.count...]) < 1e-6, "the outgoing on as scheduled")
        await playback.state { $0.cutSkip() }
        #expect(!(await outgoingLeft(playback)))
        #expect(await playback.state { $0.buffering }, "waiting on the incoming as after any cut")
    }

    @Test func cutsAsTheIncomingFails() async throws {
        let files = try self.files(two: Data(repeating: 0x55, count: 4_096))
        let (playback, _) = try await skipping(to: "two", files)
        await downloaded(playback)
        #expect(!(await outgoingLeft(playback)))
        #expect(await playback.state { $0.heard == nil }, "ended on its failure, which the player answers")
    }

    @Test func aSeekWhileTheIncomingOpensCutsToTheSeek() async throws {
        let files = try self.files()
        let (playback, _) = try await skipping(to: "two", files) { $0.seek(to: 1.5, session: 2) }
        await downloaded(playback)
        let output = await playback.heard(seconds: 0.5)
        let decoded = try DecodableFile("two", in: files).decode(from: 72_000, limit: 24_000)
        #expect(largestError(output[480..<24_000], decoded[480...]) < 1e-6, "the incoming alone from the seek")
    }

    @Test func aPauseWhileTheIncomingOpensResumesOnTheIncoming() async throws {
        let files = try self.files()
        let (playback, _) = try await skipping(to: "two", files) { $0.pause() }
        await downloaded(playback)
        playback.engine.send { $0.resume() }
        let output = await playback.heard(seconds: 1)
        // Past the buffers' fade in, within where a blend would be
        let incoming = try DecodableFile("two", in: files).decode()
        let length = Int(PlaybackEngine.skipBlendSeconds * Fixtures.rate)
        #expect(largestError(output[4_800..<length], incoming[4_800...]) < 1e-6, "paused, it cut rather than blend")
    }

    @Test func cutsAwayFromOneSpeed() async throws {
        // The incoming opens silent, so early sound is the outgoing
        let files = try self.files(two: Fixtures.opusWebM(Fixtures.signal(frames: 240_000, silence: 24_000)))
        let (playback, _) = try await skipping(to: "two", files, setUp: { $0.setSpeed(1.25) })
        #expect(!(await outgoingLeft(playback)), "played as with the setting off")
        await downloaded(playback)
        let output = await playback.render(seconds: 0.5)
        #expect(peak(output[playback.held..<14_400]) < 0.01, "nothing of the outgoing past the limiter's fade, the held sound dropped")
        // Behind by what the time-pitch holds, as at any start
        let position = await playback.pinnedPosition()
        #expect(abs(position * Fixtures.rate - 1.25 * Double(output.count)) < 1_024, "the incoming's own time, from its start")
    }

    @Test func cutsWhileADeckIsAttached() async throws {
        let files = try self.files()
        let curve = try #require(Stretch([(0, 1), (48_000, 1.04)]))
        // As Automix attaches at its blend, a deck that fails to attach leaves the skip to blend and fail below
        let (playback, _) = try await skipping(to: "two", files, first: { engine in
            guard let heard = engine.heard, let rate = heard.sampleRate,
                  let deck = Stretch.Reader(curve: curve, from: heard.position, rate: rate) else { return }
            heard.startDeck(deck)
        })
        #expect(!(await outgoingLeft(playback)), "cut rather than blended")
        let output = await playback.heard(seconds: 0.5)
        let decoded = try DecodableFile("two", in: files).decode(limit: 24_000)
        #expect(largestError(output[480..<24_000], decoded[480...]) < 1e-6, "the incoming alone from its start")
    }

    @Test func aSecondSkipWhileTheFirstWaitsPlaysItAlone() async throws {
        var files = try self.files()
        files["three"] = try Fixtures.opusWebM(long)
        let three = try AudioItem.fixture("three", in: files)
        let (playback, _) = try await skipping(to: "two", files) { $0.play(three, from: 0, paused: false, blending: true, session: 3) }
        let output = await playback.heard(seconds: 0.5)
        let decoded = try DecodableFile("three", in: files).decode(limit: 24_000)
        #expect(largestError(output[480..<24_000], decoded[480...]) < 1e-6, "the third alone from its start")
        #expect(!playback.events.contains(.started(id: "two")))
    }

    @Test func cancelsSkippedFromDownloadImmediatelyWhileBlending() async throws {
        let files = try self.files()
        let source = StallingByteSource(files: files, stalling: "two", after: 1)
        let (playback, _) = try await skipping(to: "two", files, source: source)
        let (hasSkipped, downloadCleared) = await playback.state { ($0.skippedFrom != nil, $0.skippedFrom?.download == nil) }
        #expect(hasSkipped && downloadCleared, "outgoing download stopped straight away while waiting for incoming")
    }

    @Test func cutSkipWhilePausedClearsOutgoingBuffersWithoutCrossingBackOnResume() async throws {
        let files = try self.files()
        let source = StallingByteSource(files: files, stalling: "two", after: 1)
        let (playback, _) = try await skipping(to: "two", files, source: source)
        await playback.state { engine in
            engine.pause()
            engine.cutSkip()
        }
        #expect(!(await outgoingLeft(playback)), "paused cutSkip drops outgoing buffers before resume")
        await playback.state { $0.resume() }
        #expect(await playback.state { $0.heard?.item.id == "two" })
        #expect(!playback.events.contains(.advanced(id: "one")), "never crosses backwards into outgoing track")
    }
}
