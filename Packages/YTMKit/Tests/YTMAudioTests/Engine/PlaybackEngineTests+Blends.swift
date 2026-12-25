import Foundation
import Synchronization
import Testing
@testable import YTMAudio

/// Rising click edges above 0.1, scanned over a contiguous buffer to avoid debug generic-iterator overhead.
private func clickOnsets(in samples: [Float]) -> [Int] {
    samples.withUnsafeBufferPointer { buffer in
        guard buffer.count > 1, let base = buffer.baseAddress else { return [] }
        var onsets: [Int] = []
        var previous = base[0]
        Fixtures.each(1..<buffer.count) { index in
            let current = base[index]
            if current >= 0.1 && previous < 0.1 {
                onsets.append(index)
            }
            previous = current
        }
        return onsets
    }
}

/// Caches encoded files, decoded PCM and real Automix analyses for the shared stretched click pair so parallel
/// blend tests do not repeat Opus encoding, full-track decoding or metering.
private final class StretchedCache: Sendable {
    static let shared = StretchedCache()

    /// Two click tracks 5% apart, which Automix meets on one clock
    let oneClicks: [Float]
    let twoClicks: [Float]
    let oneClickOnsets: [Int]
    let twoClickOnsets: [Int]
    private let encoded = Mutex<[String: Data]?>(nil)
    private let analysesTask = Mutex<Task<(one: AutomixAnalyses, two: AutomixAnalyses), any Error>?>(nil)
    private let decodedOneTask = Mutex<Task<[Float], any Error>?>(nil)
    private let decodedTwoTask = Mutex<Task<[Float], any Error>?>(nil)

    private init() {
        let one = clicks(120, seconds: 60)
        let two = clicks(126, seconds: 45)
        oneClicks = one
        twoClicks = two
        oneClickOnsets = clickOnsets(in: one)
        twoClickOnsets = clickOnsets(in: two)
    }

    func files() throws -> [String: Data] {
        try encoded.withLock { cached -> [String: Data] in
            if let cached { return cached }
            let built = [
                "one": try Fixtures.opusWebM(oneClicks),
                "two": try Fixtures.opusWebM(twoClicks),
            ]
            cached = built
            return built
        }
    }

    private static func memo<T: Sendable>(
        _ slot: borrowing Mutex<Task<T, any Error>?>,
        build: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let task = slot.withLock { existing -> Task<T, any Error> in
            if let existing { return existing }
            let created = Task(operation: build)
            existing = created
            return created
        }
        return try await task.value
    }

    func analyses() async throws -> (one: AutomixAnalyses, two: AutomixAnalyses) {
        try await Self.memo(analysesTask) {
            let files = try self.files()
            let playback = OfflinePlayback(files: files)
            let one = try AudioItem.fixture("one", in: files)
            let two = try AudioItem.fixture("two", in: files)
            playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
            playback.engine.send { $0.setNext(two, .automix, session: 1) }
            for _ in 0..<300 {
                guard await playback.state({ $0.plan == nil }) else { break }
                _ = await playback.render(seconds: 0.1)
            }
            let result = await playback.state { engine -> (one: AutomixAnalyses, two: AutomixAnalyses)? in
                guard let oneAnalyses = engine.producing?.analyses, oneAnalyses.tail != nil,
                      let twoAnalyses = engine.next?.analyses, twoAnalyses.intro != nil
                else { return nil }
                return (one: oneAnalyses, two: twoAnalyses)
            }
            return try #require(result, "cached stretched analyses")
        }
    }

    func decodedOne() async throws -> [Float] {
        try await Self.memo(decodedOneTask) {
            try DecodableFile("one", in: try self.files()).decode()
        }
    }

    func decodedTwo() async throws -> [Float] {
        try await Self.memo(decodedTwoTask) {
            try DecodableFile("two", in: try self.files()).decode()
        }
    }
}

/// Automix's blends on two decks, and every way one is left
extension PlaybackEngineTests {
    func stretched() throws -> [String: Data] {
        try StretchedCache.shared.files()
    }

    func decodedStretchedOne() async throws -> [Float] {
        try await StretchedCache.shared.decodedOne()
    }

    func decodedStretchedTwo() async throws -> [Float] {
        try await StretchedCache.shared.decodedTwo()
    }

    static func fixture(
        _ name: String, in files: [String: Data], analyses: AutomixAnalyses?, analysed: (@Sendable (AutomixAnalyses) -> Void)? = nil
    ) throws -> AudioItem {
        let plain = try AudioItem.fixture(name, in: files)
        guard analyses != nil || analysed != nil else { return plain }
        return AudioItem(
            id: plain.id, url: plain.url, headers: plain.headers, contentLength: plain.contentLength,
            cacheKey: plain.cacheKey, loudnessDB: plain.loudnessDB, refresh: plain.refresh, analyses: analyses, analysed: analysed
        )
    }

    typealias Blend = (playback: OfflinePlayback, output: [Float], start: Int, decks: Automix.Decks, length: Int)

    /// Plays one into two by Automix until the blend is planned, `tracker` seeding its beats: the output so far, and
    /// the blend's start, decks and length
    func plannedBlend(
        _ files: [String: Data],
        tracker: (any BeatTracking)? = nil,
        skipSilence: Bool = false,
        cachedAnalyses: Bool = false
    ) async throws -> Blend {
        let playback = OfflinePlayback(files: files)
        var oneAnalyses: AutomixAnalyses?
        var twoAnalyses: AutomixAnalyses?
        if tracker == nil, cachedAnalyses {
            let cachedFiles = try StretchedCache.shared.files()
            let matchesOne = files["one"] == cachedFiles["one"]
            let matchesTwo = files["two"] == cachedFiles["two"]
            if matchesOne || matchesTwo {
                let cached = try await StretchedCache.shared.analyses()
                if matchesOne { oneAnalyses = cached.one }
                if matchesTwo { twoAnalyses = cached.two }
            }
        }
        let one = try Self.fixture("one", in: files, analyses: oneAnalyses)
        let two = try Self.fixture("two", in: files, analyses: twoAnalyses)
        playback.engine.send { engine in
            engine.beatTracker = tracker
            engine.skipSilence = skipSilence
        }
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .automix, session: 1) }
        var output: [Float] = []
        for _ in 0..<300 {
            guard await playback.state({ $0.plan == nil }) else { break }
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
        let planned = try await plannedBlend(files, cachedAnalyses: true)
        let blend = await played(planned, to: planned.start + 9_600)
        try #require(await blend.playback.state { $0.heard?.item.id == "two" && $0.fade != nil && $0.producing?.deck != nil }, "mid blend")
        return blend
    }

    /// As heard, past the limiter's delay, so its frames line up with the player's
    func playedOut(_ blend: Blend) async -> [Float] {
        var output = blend.output
        for _ in 0..<150 {
            guard !blend.playback.events.contains(.finished) else { break }
            output += await blend.playback.render(seconds: 1)
        }
        return Array(output.dropFirst(blend.playback.held))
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

    /// Verifies both decks' clicks stay aligned and land within `tolerance` frames across a stretched blend
    private func expectAlignedClicks(
        in output: [Float], outOnsets: [Int], inOnsets: [Int], blend: Blend, inOrigin: Int, inScale: Double = 1, tolerance: Int
    ) throws {
        let minBeat = blend.start + 2_400
        let maxBeat = blend.start + blend.length - 2_400
        let extract = { (onsets: [Int], deck: Stretch, origin: Int, scale: Double) -> [Int] in
            var beats: [Int] = []
            for onset in onsets {
                let beat = blend.start + Int(deck.playedFrames(Double(onset - origin) * scale).rounded())
                if beat >= minBeat && beat <= maxBeat {
                    beats.append(beat)
                }
            }
            return beats
        }
        let (out, into) = (
            extract(outOnsets, blend.decks.outgoing, blend.start, 1),
            extract(inOnsets, blend.decks.incoming, inOrigin, inScale)
        )
        #expect(out.count > 8 && into.count > 8, "both decks' beats through the blend")
        #expect(out.allSatisfy { beat in into.contains { abs($0 - beat) <= tolerance } }, "one beat at a time")
        for beat in out + into {
            // The first frame over half the loudest within 50 ms, so the earlier of two clicks apart
            let near = (beat - 2_400)..<(beat + 2_400)
            let loudest = peak(output[near])
            let threshold = loudest / 2
            var found: Int?
            output.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                for frame in near where abs(base[frame]) >= threshold {
                    found = frame
                    break
                }
            }
            let onset = try #require(found)
            #expect(abs(onset - beat) <= tolerance, "within \(tolerance) frames at \(beat)")
        }
    }

    @Test func blendsTwoDecksOnOneClockOntoTheIncomingWhole() async throws {
        let files = try stretched()
        let blend = try await plannedBlend(files)
        let output = await playedOut(blend)
        let outgoing = try await decodedStretchedOne()
        let incoming = try await decodedStretchedTwo()
        expectSame(output[480..<blend.start], outgoing[480...], "the first item whole up to the blend")
        try expectAlignedClicks(
            in: output, outOnsets: StretchedCache.shared.oneClickOnsets, inOnsets: StretchedCache.shared.twoClickOnsets,
            blend: blend, inOrigin: incoming.leadingSound, tolerance: 48
        )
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
        let output = await playback.heard(seconds: 0.5)
        let decoded = try DecodableFile("two", in: files).decode(from: 240_000, limit: 24_000)
        expectSame(output[480..<24_000], decoded[480...], "the incoming alone from the seek")
        #expect(!playback.events.contains(.nextDropped))
    }

    @Test func seeksBeforeTheBlendIsHeardOntoTheOutgoingAlone() async throws {
        let files = try stretched()
        let planned = try await plannedBlend(files, cachedAnalyses: true)
        // A second short of the blend, which is scheduled further ahead
        let playback = await played(planned, to: planned.start - 48_000).playback
        let (unheard, alone) = await playback.state { engine in
            let unheard = engine.fade != nil && engine.heard !== engine.producing && engine.heard?.deck != nil && engine.producing?.deck != nil
            engine.seek(to: 10, session: 1)
            return (unheard, Self.alone(engine))
        }
        try #require(unheard, "both decks attached, the blend not yet heard")
        #expect(alone, "no deck and no fade")
        let output = await playback.heard(seconds: 0.5)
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
        await playback.state { $0.producing?.download }?.value
        // All scheduled now, but the player can take a moment to pick it up, which a device's own pace gives it
        try await Task.sleep(for: .milliseconds(200))
        let output = await playback.heard(seconds: 0.5)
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
        expectHandedBack(blend.output, try await decodedStretchedTwo(), blend)
    }

    @Test func plansNoBlendUntilTheOneUnderWayEnds() async throws {
        let playback = try await plannedBlend(stretched(), cachedAnalyses: true).playback
        let (during, after) = await playback.state { engine in
            guard let plan = engine.plan else { return (true, false) }
            engine.plan = nil
            engine.fade = Fade(from: plan.from, length: 1, mixer: plan.mixer)
            engine.planFade(waitForModels: false)
            let during = engine.plan != nil
            engine.fade = nil
            engine.planFade(waitForModels: false)
            return (during, engine.plan != nil)
        }
        #expect(!during, "a plan made now would start late, over the fade")
        #expect(after)
    }

    @Test func resumesMidBlendOnTheIncoming() async throws {
        let files = try stretched()
        let incoming = try await decodedStretchedTwo()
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
        let output = await blend.playback.heard(seconds: 0.5)
        // Decoded from a seek too, as Opus differs a little there from a decode from the start
        let decoded = try DecodableFile("two", in: files).decode(from: Int64((at * Fixtures.rate).rounded()), limit: 24_000)
        expectSame(output[480..<24_000], decoded[480...], "the incoming alone from the clock's position")
    }

    @Test func keepsBothDecksThroughAPauseResumedAtOnce() async throws {
        let files = try stretched()
        let incoming = try await decodedStretchedTwo()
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
        blend.start -= try await decodedStretchedOne().leadingSound
        blend = await played(blend, to: blend.start + 9_600)
        let outgoing = await blend.playback.state { Kept($0.fade?.from) }
        try #require(await blend.playback.state { _ in outgoing.value?.deck != nil }, "mid blend")
        let output = await playedOut(blend)
        let ended = await blend.playback.state { _ in outgoing.value?.finished == true }
        #expect(ended, "its decoder ended under its deck, at the sound end skip silence cuts")
        expectHandedBack(output, try await decodedStretchedTwo(), blend)
        #expect(blend.playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two"), .finished])
    }

    /// Its sound end set where its deck is, before the ramp, so its deck plays out off speed 1, or just past the hand
    /// back, so it is handed back and drains to the end
    @Test(arguments: [false, true])
    func dropsTheDeckOfAnIncomingThatEnds(pastTheHandBack: Bool) async throws {
        let files = try stretched()
        let incoming = try await decodedStretchedTwo()
        let planned = try await plannedBlend(files, skipSilence: true, cachedAnalyses: true)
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
            let end = blend.start - (try await decodedStretchedOne().leadingSound) + blend.length
            expectSame(output[end..<(end + 2_000)], incoming[back...], "handed back to its end")
        }
    }

    @Test func waitsForTheDeckToDrainBeforePlanningTheNextBlend() async throws {
        var files = try stretched()
        files["three"] = try Fixtures.opusWebM(first)
        let three = try AudioItem.fixture("three", in: files)
        let blend = try await midBlend(files)
        blend.playback.engine.send { $0.setNext(three, .automix, session: 1) }
        for _ in 0..<50 {
            guard await blend.playback.state({ $0.next?.leadTrimmed != true }) else { break }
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

    @Test func blendsAcrossDifferentSampleRates() async throws {
        let twoRate = 44_100.0
        let twoClicks = clicks(126, seconds: 45, rate: twoRate, floor: 0)
        let files = [
            "one": try stretched()["one", default: Data()],
            "two": try Fixtures.aacMP4(twoClicks, rate: twoRate, edited: true),
        ]
        let blend = try await plannedBlend(files)
        let output = await playedOut(blend)
        let outgoing = try await decodedStretchedOne()
        let incoming = try DecodableFile("two", in: files).decode()
        expectSame(output[480..<blend.start], outgoing[480...], "the first item whole up to the blend")
        try expectAlignedClicks(
            in: output, outOnsets: StretchedCache.shared.oneClickOnsets, inOnsets: clickOnsets(in: twoClicks),
            blend: blend, inOrigin: incoming.leadingSound, inScale: Fixtures.rate / twoRate, tolerance: 96
        )
        #expect(blend.playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two"), .finished])
    }

    @Test func replansWhenNextSungArrivesBeforeBlendStart() async throws {
        let files = try stretched()
        let plainOne = try AudioItem.fixture("one", in: files)
        let plainTwo = try AudioItem.fixture("two", in: files)
        var oneAnalyses = AutomixAnalyses()
        oneAnalyses.tail = .init(end: Int64(60 * Fixtures.rate), analysis: analysed(clicks(120, from: 0.125, for: 30)))
        var twoAnalyses = AutomixAnalyses()
        twoAnalyses.intro = analysed(clicks(126, from: 0, for: 30))
        let one = AudioItem(
            id: plainOne.id, url: plainOne.url, headers: [:], contentLength: plainOne.contentLength, cacheKey: plainOne.cacheKey,
            loudnessDB: 0, refresh: plainOne.refresh, analyses: oneAnalyses
        )
        let two = AudioItem(
            id: plainTwo.id, url: plainTwo.url, headers: [:], contentLength: plainTwo.contentLength, cacheKey: plainTwo.cacheKey,
            loudnessDB: 0, refresh: plainTwo.refresh, analyses: twoAnalyses
        )
        let playback = OfflinePlayback(files: files)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .automix, session: 1) }
        for _ in 0..<300 {
            guard await playback.state({ $0.plan == nil }) else { break }
            _ = await playback.render(seconds: 0.1)
        }
        let before = try #require(await playback.state { $0.plan?.length }, "initial 4-bar blend with unknown voices")
        let upgraded = await playback.state { engine -> Int64? in
            engine.updateNextSung(Sung(current: [0..<10], next: [30..<40]), session: 1)
            return engine.plan?.length
        }
        let after = try #require(upgraded, "replanned blend once timed lyrics arrive")
        // 4 bars at 123 BPM is around 7.8 s, upgraded to 8 bars around 15.6 s once both songs' singing is known
        #expect(before < Int64(10 * Fixtures.rate) && after > Int64(14 * Fixtures.rate), "\(before) -> \(after)")
    }

    @Test func normalisationMovesAVocalPickupOnlyBeforeItStarts() async throws {
        // A 32 dB decay over the final four seconds, with the incoming vocal attenuated by normalisation.
        let noise = Fixtures.noise(frames: 480_000, seed: 1)
        let fading = Fixtures.wave(noise.count) { frame in
            noise[frame] * pow(10, -Float(max(frame - 288_000, 0)) / 120_000)
        }
        let (playback, _, one, two) = try OfflinePlayback.pair(fading, Fixtures.noise(frames: 336_000, seed: 2), loudnessDB: (0, -18))
        playback.engine.send { engine in
            engine.play(one, from: 0, paused: false, session: 1)
            engine.setNext(two, .automix, sung: Sung(current: [0..<4], next: [0..<2]), session: 1)
        }
        var played = 0
        for _ in 0..<40 {
            guard await playback.state({ $0.plan == nil }) else { break }
            played += await playback.render(seconds: 0.1).count
        }
        let normalised = try #require(await playback.state { $0.plan?.start })
        let start = try #require(await playback.state { engine in
            engine.normalise = nil
            return engine.plan?.start
        })
        #expect(start < normalised, "the louder entrance meets the decay earlier")

        _ = await playback.render(seconds: Double(start - Int64(played)) / Fixtures.rate + 0.1)
        let kept = await playback.state { engine in
            guard let pickup = engine.scheduled.first, pickup.start == start, pickup.frames == 14_400,
                  pickup.track === engine.heard, pickup.track.item.id == two.id else { return false }
            engine.normalise = 1
            return engine.plan == nil && engine.scheduled.first?.buffer === pickup.buffer
        }
        #expect(kept, "the 300 ms pickup already playing stays scheduled")
    }

    @Test func pinsClockToIncomingStartWhenCrossing() async throws {
        let files = try stretched()
        let planned = try await plannedBlend(files, cachedAnalyses: true)
        let before = await played(planned, to: planned.start - 4_096)
        let outgoingTime = await before.playback.pinnedPosition()
        #expect(outgoingTime > 20, "clock sits near the end of the outgoing track before crossing")
        for _ in 0..<200 {
            guard await before.playback.state({ $0.heard?.item.id != "two" }) else { break }
            // Waits for the player's callback, which moves `heard` on, so a late one can't leave the sound far ahead
            _ = await before.playback.render(seconds: 0.02)
        }
        // The pin itself, without the wall time a loaded runner adds before this reads it
        let (heard, incomingTime) = await before.playback.state { ($0.heard?.item.id, $0.clock.position(at: 0)) }
        #expect(heard == "two")
        #expect(incomingTime < 0.5, "clock pinned to the incoming's start at crossing, got \(incomingTime)")
    }
}
