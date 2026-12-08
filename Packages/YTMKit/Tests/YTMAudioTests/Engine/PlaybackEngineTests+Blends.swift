import Foundation
import Testing
@testable import YTMAudio

/// Automix's blends on two decks, and every way one is left
extension PlaybackEngineTests {
    /// Two click tracks 5% apart, which Automix meets on one clock, their voice read as unsung so no cap applies
    private static let stretchedClicks = (one: clicks(120, seconds: 60), two: clicks(126, seconds: 45))

    func stretched() throws -> [String: Data] {
        ["one": try Fixtures.opusWebM(Self.stretchedClicks.one), "two": try Fixtures.opusWebM(Self.stretchedClicks.two)]
    }

    typealias Blend = (playback: OfflinePlayback, output: [Float], start: Int, decks: Automix.Decks, length: Int)

    /// Plays one into two by Automix until the blend is planned, `tracker` seeding its beats: the output so far, and
    /// the blend's start, decks and length
    func plannedBlend(_ files: [String: Data], tracker: (any BeatTracking)? = nil, skipSilence: Bool = false) async throws -> Blend {
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        playback.engine.send { engine in
            engine.beatTracker = tracker
            engine.skipSilence = skipSilence
        }
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .automix, session: 1) }
        var output: [Float] = []
        for _ in 0..<300 where await playback.state({ $0.plan == nil }) {
            output += await playback.render(seconds: 0.1)
        }
        let planned = await playback.state { engine in
            engine.plan.flatMap { plan in plan.decks.map { (Int(plan.start), $0, Int(plan.length)) } }
        }
        let (start, decks, length) = try #require(planned, "a stretched blend")
        return (playback, output, start, decks, length)
    }

    /// `blend` played on to its output frame `frame`
    func played(_ blend: Blend, to frame: Int) async -> Blend {
        var blend = blend
        blend.output += await blend.playback.render(seconds: Double(frame - blend.output.count) / Fixtures.rate)
        return blend
    }

    /// `plannedBlend` played a little into the blend, so the incoming is heard
    private func midBlend(_ files: [String: Data]) async throws -> Blend {
        let planned = try await plannedBlend(files)
        let blend = await played(planned, to: planned.start + 9_600)
        try #require(await blend.playback.state { $0.heard?.item.id == "two" && $0.fade != nil && $0.producing?.deck != nil }, "mid blend")
        return blend
    }

    func playedOut(_ blend: Blend) async -> [Float] {
        var output = blend.output
        for _ in 0..<300 where !blend.playback.events.contains(.finished) {
            output += await blend.playback.render(seconds: 0.5)
        }
        return output
    }

    /// No deck and no fade left
    private static func alone(_ engine: isolated PlaybackEngine) -> Bool {
        engine.fade == nil && ![engine.heard, engine.producing].contains { $0?.deck != nil }
    }

    /// From the blend's end on, the incoming whole from the song frame its deck handed back at
    func expectHandedBack(_ output: [Float], _ incoming: [Float], _ blend: Blend) {
        let back = incoming.leadingSound + Stretch.nearest(blend.decks.incoming.songFrames(Double(blend.length)))
        expectSame(output[(blend.start + blend.length)...].prefix(48_000), incoming[back...], "the second item whole from the hand back")
    }

    /// The clock within 1 ms of the incoming's song frame its deck plays at the frame the player last rendered
    private func expectClock(_ blend: Blend, lead: Int) async {
        let (rendered, seconds) = await blend.playback.state { engine in
            engine.pinClock()
            return (engine.graph.renderedSample()?.sample, engine.clock.position(at: 0))
        }
        let song = rendered.map { Double(lead) + blend.decks.incoming.songFrames(Double($0) - Double(blend.start)) }
        #expect(song.map { abs(seconds * Fixtures.rate - $0) < 48 } == true, "\(seconds * Fixtures.rate) against \(String(describing: song))")
    }

    @Test func blendsTwoDecksOnOneClockOntoTheIncomingWhole() async throws {
        let files = try stretched()
        let blend = try await plannedBlend(files)
        let output = await playedOut(blend)
        let outgoing = try DecodableFile("one", in: files).decode()
        let incoming = try DecodableFile("two", in: files).decode()
        expectSame(output[480..<blend.start], outgoing[480...], "the first item whole up to the blend")
        // Each deck's clicks within the blend where its curve plays them
        let heard = { (clicks: [Float], deck: Stretch, origin: Int) in
            clicks.indices.dropFirst().filter { clicks[$0] >= 0.1 && clicks[$0 - 1] < 0.1 }
                .map { blend.start + Int(deck.playedFrames(Double($0 - origin)).rounded()) }
                .filter { $0 - 2_400 >= blend.start && $0 + 2_400 <= blend.start + blend.length }
        }
        let (out, into) = (
            heard(Self.stretchedClicks.one, blend.decks.outgoing, blend.start),
            heard(Self.stretchedClicks.two, blend.decks.incoming, incoming.leadingSound)
        )
        #expect(out.count > 8 && into.count > 8, "both decks' beats through the blend")
        #expect(out.allSatisfy { beat in into.contains { abs($0 - beat) <= 48 } }, "one beat at a time")
        for beat in out + into {
            // The first frame over half the loudest within 50 ms, so the earlier of two clicks apart
            let near = (beat - 2_400)..<(beat + 2_400)
            let loudest = near.map { abs(output[$0]) }.max() ?? 0
            let onset = try #require(near.first { abs(output[$0]) >= loudest / 2 })
            #expect(abs(onset - beat) <= 48, "within 1 ms at \(beat)")
        }
        expectHandedBack(output, incoming, blend)
        #expect(blend.playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two"), .finished])
    }

    @Test func seeksMidBlendOntoTheIncomingAlone() async throws {
        let files = try stretched()
        let playback = try await midBlend(files).playback
        let alone = await playback.state { engine in
            engine.seek(to: 5, session: 1)
            return Self.alone(engine)
        }
        #expect(alone, "no deck and no fade")
        let output = await playback.render(seconds: 0.5)
        let decoded = try DecodableFile("two", in: files).decode(from: 240_000, limit: 24_000)
        expectSame(output[480..<24_000], decoded[480...], "the incoming alone from the seek")
        #expect(!playback.events.contains(.nextDropped))
    }

    @Test func seeksBeforeTheBlendIsHeardOntoTheOutgoingAlone() async throws {
        let files = try stretched()
        let planned = try await plannedBlend(files)
        // A second short of the blend, which is scheduled further ahead
        let playback = await played(planned, to: planned.start - 48_000).playback
        let (unheard, alone) = await playback.state { engine in
            let unheard = engine.fade != nil && engine.heard !== engine.producing && engine.heard?.deck != nil && engine.producing?.deck != nil
            engine.seek(to: 10, session: 1)
            return (unheard, Self.alone(engine))
        }
        try #require(unheard, "both decks attached, the blend not yet heard")
        #expect(alone, "no deck and no fade")
        let output = await playback.render(seconds: 0.5)
        let decoded = try DecodableFile("one", in: files).decode(from: 480_000, limit: 24_000)
        expectSame(output[480..<24_000], decoded[480...], "the outgoing alone from the seek, nothing mixed")
        #expect(playback.events.contains(.nextDropped))
    }

    @Test func skipsMidBlendToTheThirdAlone() async throws {
        var files = try stretched()
        files["three"] = try Fixtures.opusWebM(first)
        let three = try AudioItem.fixture("three", in: files)
        let playback = try await midBlend(files).playback
        playback.engine.send { $0.play(three, from: 0, paused: false, blending: true, session: 2) }
        let output = await playback.render(seconds: 0.5)
        let decoded = try DecodableFile("three", in: files).decode(limit: 24_000)
        expectSame(output[480..<24_000], decoded[480...], "the third alone from its start")
        #expect(await playback.state { $0.fade == nil && $0.skippedFrom == nil }, "cut, not blended")
    }

    @Test func dropsTheSongAfterTheIncomingMidBlendLeavingItsDeck() async throws {
        var files = try stretched()
        files["three"] = try Fixtures.opusWebM(first)
        let three = try AudioItem.fixture("three", in: files)
        var blend = try await midBlend(files)
        // Queued once the incoming is heard, as the player does, then dropped
        let left = await blend.playback.state { engine in
            engine.setNext(three, .automix, session: 1)
            engine.setNext(nil, .automix, session: 1)
            return engine.next == nil && engine.fade != nil && engine.producing?.deck != nil
        }
        #expect(left, "the blend and the incoming's deck left as they were")
        blend.output = await playedOut(blend)
        expectHandedBack(blend.output, try DecodableFile("two", in: files).decode(), blend)
    }

    @Test func resumesMidBlendOnTheIncoming() async throws {
        let files = try stretched()
        let incoming = try DecodableFile("two", in: files).decode()
        let planned = try await midBlend(files)
        let blend = await played(planned, to: planned.start + planned.length / 2)
        await expectClock(blend, lead: incoming.leadingSound)
        let (at, alone) = await blend.playback.state { engine in
            engine.pause()
            // As the pause's delayed stop does
            engine.graph.engine.stop()
            let at = engine.clock.position()
            engine.resume()
            return (at, Self.alone(engine))
        }
        #expect(alone, "no deck and no fade")
        let output = await blend.playback.render(seconds: 0.5)
        // Decoded from a seek too, as Opus differs a little there from a decode from the start
        let decoded = try DecodableFile("two", in: files).decode(from: Int64((at * Fixtures.rate).rounded()), limit: 24_000)
        expectSame(output[480..<24_000], decoded[480...], "the incoming alone from the clock's position")
    }

    @Test func keepsBothDecksThroughAPauseResumedAtOnce() async throws {
        let files = try stretched()
        let incoming = try DecodableFile("two", in: files).decode()
        let planned = try await midBlend(files)
        let blend = await played(planned, to: planned.start + planned.length / 2)
        await expectClock(blend, lead: incoming.leadingSound)
        let kept = await blend.playback.state { engine in
            engine.pause()
            engine.resume()
            return engine.fade?.from.deck != nil && engine.producing?.deck != nil
        }
        #expect(kept, "both decks and the blend kept")
        let after = await played(blend, to: blend.start + blend.length + 48_000)
        await expectClock(after, lead: incoming.leadingSound)
        expectHandedBack(await playedOut(after), incoming, blend)
    }

    @Test func blendsOntoTheOutgoingsSoundEndWithSkipSilence() async throws {
        let files = try stretched()
        let planned = try await plannedBlend(files, skipSilence: true)
        var blend = planned
        // Output frames, which skip silence starts at the outgoing's first sound
        blend.start -= try DecodableFile("one", in: files).decode().leadingSound
        blend = await played(blend, to: blend.start + 9_600)
        let outgoing = await blend.playback.state { Kept($0.fade?.from) }
        try #require(await blend.playback.state { _ in outgoing.value?.deck != nil }, "mid blend")
        let output = await playedOut(blend)
        let ended = await blend.playback.state { _ in outgoing.value?.finished == true }
        #expect(ended, "its decoder ended under its deck, at the sound end skip silence cuts")
        expectHandedBack(output, try DecodableFile("two", in: files).decode(), blend)
        #expect(blend.playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two"), .finished])
    }

    /// Its sound end set where its deck is, before the ramp, so its deck plays out off speed 1, or just past the hand
    /// back, so it is handed back and drains to the end
    @Test(arguments: [false, true])
    func dropsTheDeckOfAnIncomingThatEnds(pastTheHandBack: Bool) async throws {
        let files = try stretched()
        let incoming = try DecodableFile("two", in: files).decode()
        let planned = try await plannedBlend(files, skipSilence: true)
        let back = incoming.leadingSound + Stretch.nearest(planned.decks.incoming.songFrames(Double(planned.length)))
        let blend = await played(planned, to: planned.start)
        let track = await blend.playback.state { engine in
            engine.producing?.foundEnd = engine.fade == nil ? nil : pastTheHandBack ? Int64(back + 2_000) : engine.producing?.position
            return Kept(engine.producing)
        }
        try #require(await blend.playback.state { _ in track.value?.foundEnd != nil && track.value?.deck != nil }, "mid blend")
        let output = await playedOut(blend)
        let dropped = await blend.playback.state { _ in track.value?.finished == true && track.value?.deck == nil }
        #expect(dropped, "its deck dropped")
        #expect(blend.playback.events.last == .finished)
        if pastTheHandBack {
            let end = blend.start - (try DecodableFile("one", in: files).decode().leadingSound) + blend.length
            expectSame(output[end..<(end + 2_000)], incoming[back...], "handed back to its end")
        }
    }

    @Test func waitsForTheDeckToDrainBeforePlanningTheNextBlend() async throws {
        var files = try stretched()
        files["three"] = try Fixtures.opusWebM(first)
        let three = try AudioItem.fixture("three", in: files)
        let blend = try await midBlend(files)
        blend.playback.engine.send { $0.setNext(three, .automix, session: 1) }
        for _ in 0..<50 where await blend.playback.state({ $0.next?.leadTrimmed != true }) {
            _ = await blend.playback.render(seconds: 0.1)
        }
        let unplanned = await blend.playback.state { engine in
            let decked = engine.next?.leadTrimmed == true && engine.producing?.deck != nil
            engine.planFade()
            return decked && engine.plan == nil
        }
        #expect(unplanned, "no plan while the deck holds frames its decoder has passed")
        let after = await played(blend, to: blend.start + blend.length + 48_000)
        let planned = await after.playback.state { $0.producing?.deck == nil && $0.plan?.from === $0.producing }
        #expect(planned, "planned once drained")
    }
}
