import Foundation
import Testing
@testable import YTMAudio

/// Offline has no timer, so only `cutSkip` ends a wait early
struct SkipBlendTests {
    private let long = Fixtures.signal(frames: 240_000)

    private func files(two: Data? = nil) throws -> [String: Data] {
        ["one": try Fixtures.opusWebM(long), "two": try two ?? Fixtures.opusWebM(long.map { -$0 })]
    }

    /// Plays one for a second then blends to `name`, `first` and `also` sent in the same turn, `echoing` as a skip
    /// with Automix on once one's been heard for longer than its echo, `analyses` what Automix has kept of one
    private func skipping(
        to name: String, _ files: [String: Data], source: (any ByteSource)? = nil, echoing: Bool = false, analyses: AutomixAnalyses? = nil,
        also: @escaping @Sendable (isolated PlaybackEngine) -> Void = { _ in },
        setUp: @escaping @Sendable (isolated PlaybackEngine) -> Void = { _ in },
        first: @escaping @Sendable (isolated PlaybackEngine) -> Void = { _ in }
    ) async throws -> (playback: OfflinePlayback, before: [Float]) {
        let playback = OfflinePlayback(source: source ?? MemoryByteSource(files: files))
        let (one, next) = (try PlaybackEngineTests.fixture("one", in: files, analyses: analyses), try AudioItem.fixture(name, in: files))
        playback.engine.send(setUp)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        let before = await playback.render(seconds: echoing ? 2.5 : 1)
        playback.engine.send { engine in
            first(engine)
            engine.play(next, from: 0, paused: false, blending: true, echoing: echoing, session: 2)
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
        expectClose(output[0..<length], mixed[...], within: 1e-5, "equal-power curves from the join, faded in over its first 48 frames alone")
        expectClose(output[length..<length + 10_000], incoming[length...], "the incoming alone after, from its start")
        #expect(await playback.state { $0.heard?.item.id == "two" && $0.heard?.hasSounded == true })
        #expect(!playback.events.contains(.advanced(id: "two")) && !playback.events.contains(.finished), "a play, not a crossing")
    }

    /// A skip's echo of `beat` frames as the mixer makes it, the outgoing ended past its beat and seam
    private func echoed(_ outgoing: [Float], under incoming: [Float], beat: Int) -> [Float] {
        let frames = PlaybackEngine.skipEchoBeats * beat
        let sent = beat + Int(Automix.edgeSeconds * Fixtures.rate)
        let mixer = Automix.Mixer(frames: frames, style: .skip(beat: beat), rate: Fixtures.rate)
        return mixer.mixed(StereoBuffer(Array(incoming[..<sent])), StereoBuffer(Array(outgoing[..<sent]))).left
            + mixer.mixed(StereoBuffer(Array(incoming[sent..<frames])), nil, at: sent).left
    }

    @Test(arguments: [nil, 200.0] as [Double?])
    func anEchoedSkipRingsTheOutgoingsBeatOutUnderTheIncomingFromItsStart(bpm: Double?) async throws {
        // At half level, so the outgoing's beat over the incoming stays clear of the limiter
        let quiet = long.map { $0 / 2 }
        let files = ["one": try Fixtures.opusWebM(quiet), "two": try Fixtures.opusWebM(quiet.map { -$0 })]
        var analyses: AutomixAnalyses?
        if let bpm {
            var intro = Automix.Analysis.empty
            intro.beats = Automix.Beats(period: 60 * Fixtures.rate / bpm, first: 0, downbeat: nil)
            analyses = AutomixAnalyses()
            analyses?.intro = intro
        }
        // Half a second with no beat known, and 200 BPM is taken an octave down, nearer that
        let beat = bpm == nil ? 24_000 : 28_800
        let frames = PlaybackEngine.skipEchoBeats * beat
        let (playback, before) = try await skipping(to: "two", files, echoing: true, analyses: analyses)
        await downloaded(playback)
        let output = await playback.heard(seconds: Double(frames) / Fixtures.rate + 0.5)
        let outgoing = try DecodableFile("one", in: files).decode(from: Int64(before.count), limit: frames)
        let incoming = try DecodableFile("two", in: files).decode()
        let join = Int(PlaybackEngine.joinFadeInSeconds * Fixtures.rate)
        expectClose(
            output[join..<frames], echoed(outgoing, under: incoming, beat: beat)[join...], within: 1e-5,
            "one beat on from the last frame rendered, then its echoes, under the incoming from its first frame"
        )
        expectClose(output[frames..<frames + 10_000], incoming[frames...], "the incoming alone and whole once the echo has rung out")
        #expect(await playback.state { $0.heard?.item.id == "two" && $0.fade == nil })
        #expect(!playback.events.contains(.advanced(id: "two")) && !playback.events.contains(.finished), "a play, not a crossing")
    }

    @Test func anEchoedSkipDecaysToSilenceWithoutAClick() async throws {
        // A steady tone, which a cut would step by up to its level, into an incoming still silent
        let tone = Fixtures.wave(240_000) { Float(0.5 * sin(Double($0) * 2 * .pi * 440 / Fixtures.rate)) }
        let files = ["one": try Fixtures.opusWebM(tone), "two": try Fixtures.opusWebM(Fixtures.signal(frames: 240_000, silence: 168_000))]
        let (playback, _) = try await skipping(to: "two", files, echoing: true)
        await downloaded(playback)
        let beat = 24_000
        let end = PlaybackEngine.skipEchoBeats * beat
        let output = await playback.heard(seconds: 2.5)
        // Each beat past its seam, where the one before still fades under it
        let levels = (0..<PlaybackEngine.skipEchoBeats).map { peak(output[($0 * beat + 960)..<(($0 + 1) * beat)]) }
        #expect(levels[0] > 0.45, "the beat it was skipped on heard as it falls away, at \(levels[0])")
        #expect(levels[1] > 0.1 && levels[1] < 0.3, "its first echo a feedback down, at \(levels[1])")
        #expect(levels[2] < levels[1] * 0.6 && levels[3] < levels[2] * 0.6, "each echo quieter, \(levels)")
        let last = peak(output[(end - 48)..<(end + 10_000)])
        #expect(last < 0.01, "rung out by the blend's end and silent after, at \(last)")
        // Past the join's own fade-in, through every seam and the end
        let worst = maxStep(output[48..<(end + 10_000)])
        #expect(worst < 0.05, "stepped by \(worst)")
    }

    @Test func anEchoedSkipJoinsAsSoonAndDecodesNoMoreOfTheOutgoingThanItsBeat() async throws {
        let files = try self.files()
        let playback = OfflinePlayback(files: files)
        let (one, two) = (try AudioItem.fixture("one", in: files), try AudioItem.fixture("two", in: files))
        // Whole in the play cache first, so the incoming opens with more at hand than the join takes
        playback.engine.send { $0.play(two, from: 0, paused: false, session: 1) }
        await downloaded(playback)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 2) }
        let before = await playback.render(seconds: 2.5)
        let outgoing = await playback.state { Kept($0.heard) }
        let ahead = await playback.state { _ in outgoing.value?.position ?? 0 }
        playback.engine.send { $0.play(two, from: 0, paused: false, blending: true, echoing: true, session: 3) }
        await downloaded(playback)
        let (joined, decoded, downloading) = await playback.state { engine in
            (engine.scheduled.first?.frames, outgoing.value?.position ?? 0, outgoing.value?.download != nil)
        }
        #expect(joined == Int(PlaybackEngine.skipBlendSeconds * Fixtures.rate), "the buffer it joins on no longer than a crossfade's")
        let sent = Int64(24_000 + Automix.edgeSeconds * Fixtures.rate)
        #expect(decoded == Int64(before.count) + sent && decoded <= ahead, "a beat and its seam of what was decoded, \(decoded) of \(ahead)")
        #expect(!downloading, "its download left stopped")
    }

    @Test func anEchoedSkipCrossfadesWhatIsDecodedWhereThatIsNoWholeBeat() async throws {
        let files = try self.files()
        // The outgoing's download stops about a quarter of a second past where it's heard, short of a beat
        let packets = try DecodableFile("one", in: files).source.packets
        let last = try #require(packets.packet(holding: 134_000)).index
        let source = StallingByteSource(files: files, stalling: "one", after: Int(packets[last].offset) + Int(packets[last].size))
        let (playback, _) = try await skipping(to: "two", files, source: source, echoing: true)
        await downloaded(playback)
        let output = await playback.heard(seconds: 1)
        let incoming = try DecodableFile("two", in: files).decode()
        let length = Int(PlaybackEngine.skipBlendSeconds * Fixtures.rate)
        expectClose(output[length..<length + 10_000], incoming[length...], "the incoming alone past a crossfade, nothing echoed or waited for")
    }

    @Test func aSkipSoonAfterAnEchoedOneCrossfadesTheSongPassedOver() async throws {
        let files = try self.files()
        let (playback, _) = try await skipping(to: "two", files, echoing: true)
        await downloaded(playback)
        _ = await playback.heard(seconds: 0.5)
        let one = try AudioItem.fixture("one", in: files)
        playback.engine.send { $0.play(one, from: 0, paused: false, blending: true, echoing: true, session: 3) }
        await downloaded(playback)
        let output = await playback.heard(seconds: 1)
        let incoming = try DecodableFile("one", in: files).decode()
        let length = Int(PlaybackEngine.skipBlendSeconds * Fixtures.rate)
        expectClose(output[length..<length + 10_000], incoming[length...], "the third song alone past a crossfade, with no echo of the second")
    }

    @Test func aSkipOverAnEchoStillWaitingOnItsDownloadBlendsOn() async throws {
        let files = try self.files()
        // The second song's download stops with its echo half mixed
        let packets = try DecodableFile("two", in: files).source.packets
        let last = try #require(packets.packet(holding: 60_000)).index
        let source = StallingByteSource(files: files, stalling: "two", after: Int(packets[last].offset) + Int(packets[last].size))
        let (playback, _) = try await skipping(to: "two", files, source: source, echoing: true)
        _ = await playback.heard(seconds: 0.5)
        #expect(await playback.state { $0.fade != nil && !$0.scheduled.isEmpty }, "still ringing, with sound queued")
        let one = try AudioItem.fixture("one", in: files)
        let blending = await playback.state { engine in
            engine.play(one, from: 0, paused: false, blending: true, echoing: true, session: 3)
            return engine.skippedFrom != nil && !engine.scheduled.isEmpty
        }
        #expect(blending, "what's queued plays on while the third opens")
    }

    @Test func anEchoRingsNoLongerThanTheSongSkippedTo() async throws {
        let files = try self.files(two: Fixtures.opusWebM(Fixtures.signal(frames: 48_000)))
        let (playback, _) = try await skipping(to: "two", files, echoing: true)
        await downloaded(playback)
        #expect(await playback.state { $0.scheduled.reduce(0) { $0 + $1.frames } } == 48_000, "a second, not the echo's two")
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
        expectClose(output[480..<length], mixed[480...], within: 1e-5, "equal-power curves from where it played into the new place")
        expectClose(output[length..<length + 10_000], incoming[length...], "the new place alone after")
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
        expectClose(output[...], outgoing[before.count...], "the outgoing on as scheduled")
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
        expectClose(output[480..<24_000], decoded[480...], "the incoming alone from the seek")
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
        expectClose(output[4_800..<length], incoming[4_800...], "paused, it cut rather than blend")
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
        expectClose(output[480..<24_000], decoded[480...], "the incoming alone from its start")
    }

    @Test func aSecondSkipWhileTheFirstWaitsPlaysItAlone() async throws {
        var files = try self.files()
        files["three"] = try Fixtures.opusWebM(long)
        let three = try AudioItem.fixture("three", in: files)
        let (playback, _) = try await skipping(to: "two", files) { $0.play(three, from: 0, paused: false, blending: true, session: 3) }
        let output = await playback.heard(seconds: 0.5)
        let decoded = try DecodableFile("three", in: files).decode(limit: 24_000)
        expectClose(output[480..<24_000], decoded[480...], "the third alone from its start")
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
