import Foundation
import Synchronization
import Testing
@testable import YTMAudio

/// The analyses an item hands on to keep
private final class Saves: Sendable {
    let kept = Mutex<[AutomixAnalyses]>([])
}

/// A beat model that never answers, as one still loading
private final class Silent: BeatTracking {
    func seed(_ mel: [Float], cpuOnly: @Sendable () -> Bool) async throws -> Automix.Seed? {
        try await Task.sleep(for: .seconds(3_600))
        return nil
    }
}

/// A beat model that answers at once and hears no steady beat
private final class Beatless: BeatTracking {
    func seed(_ mel: [Float], cpuOnly: @Sendable () -> Bool) async throws -> Automix.Seed? { nil }
}

/// A beat model held until let go, then hearing the clicks in the mel `shift` seconds late, so its grid is told from
/// the onsets', or no steady beat unless `hears`
private final class Late: BeatTracking {
    static let shift = 0.1
    private struct Gate {
        var released = false
        var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    }
    private let gate = Mutex(Gate())
    let hears: Bool

    init(hears: Bool = true) {
        self.hears = hears
    }

    /// Wakes every waiting beat request immediately rather than polling a flag.
    func release() {
        let waiters = gate.withLock { state -> [CheckedContinuation<Void, any Error>] in
            state.released = true
            let pending = Array(state.waiters.values)
            state.waiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitForRelease() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case resume, cancel, wait }
                let action = gate.withLock { state -> Action in
                    if state.released { return .resume }
                    if Task.isCancelled { return .cancel }
                    state.waiters[id] = continuation
                    return .wait
                }
                switch action {
                case .resume:
                    continuation.resume()
                case .cancel:
                    continuation.resume(throwing: CancellationError())
                case .wait:
                    break
                }
            }
        } onCancel: {
            let waiter = gate.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func seed(_ mel: [Float], cpuOnly: @Sendable () -> Bool) async throws -> Automix.Seed? {
        try await waitForRelease()
        guard hears else { return nil }
        // Each frame's loudness over the window's mean, so the clicks peak
        let bands = BeatMel.bands
        let loudness = stride(from: 0, to: mel.count, by: bands).map { mel[$0..<$0 + bands].reduce(0, +) }
        let mean = loudness.reduce(0, +) / Float(loudness.count)
        let heard = Automix.seed(beats: loudness.map { $0 - mean }, downbeats: [Float](repeating: -1, count: loudness.count))
        return heard.map { Automix.Seed(times: $0.times.map { $0 + Self.shift }, downbeats: [], gap: $0.gap) }
    }
}

extension PlaybackEngineTests {
    @Test func blendsAsWithoutTheModelWhenItRunsOutOfTime() async throws {
        let files = try stretched()
        let alone = try await plannedBlend(files)
        await expectHeard(alone.playback)
        let waited = try await plannedBlend(files, tracker: Silent())
        #expect(waited.output.count > alone.output.count, "planned once waiting ran out")
        let played = { (blend: Blend) in [blend.decks.outgoing, blend.decks.incoming].map { $0.songFrames(Double(blend.length)) } }
        #expect(
            [waited.start, waited.length] == [alone.start, alone.length] && played(waited) == played(alone),
            "the same blend from the onsets alone"
        )
        let kept = await waited.playback.state {
            $0.producing?.beatAsks[.tail]?.provisional != nil && $0.next?.beatAsks[.intro]?.provisional != nil
        }
        #expect(kept, "each window's onsets analysed once while the model is still asked")
    }

    @Test func keepsTheModelsAnswerInTime() async throws {
        let answered = try await plannedBlend(try stretched(), tracker: Beatless())
        let modelled = await answered.playback.state {
            $0.producing?.analyses.predicted(.tail) == true && $0.next?.analyses.predicted(.intro) == true
        }
        #expect(modelled, "both windows kept as the model's")
        await expectHeard(answered.playback)
    }

    @Test func plansAgainWithTheModelsBeatsBeforeTheBlend() async throws {
        let late = Late()
        defer { late.release() }
        let playback = try await plannedBlend(try stretched(), tracker: late).playback
        let (onsets, kept) = await playback.state { engine in (engine.producing?.beatAsks[.tail]?.provisional?.beats, Kept(engine.plan?.mixer)) }
        late.release()
        await answers(playback)
        let (remade, modelled, tail) = await playback.state { engine in
            (
                engine.plan.map { $0.mixer !== kept.value } == true,
                engine.producing?.analyses.predicted(.tail) == true && engine.next?.analyses.predicted(.intro) == true,
                engine.producing?.analyses.tail?.analysis.beats
            )
        }
        #expect(remade, "planned again on the model's beats")
        #expect(modelled, "both windows kept as the model's")
        let seeded = try #require(tail, "the model's grid")
        let unseeded = try #require(onsets, "the onsets' grid")
        // Both from the meter's first frame, so the model's lies its shift past the clicks the onsets found
        let off = (seeded.first - unseeded.first - Late.shift * Fixtures.rate).truncatingRemainder(dividingBy: seeded.period)
        #expect(abs(seeded.period - unseeded.period) < 0.01 * unseeded.period, "\(seeded) against \(unseeded)")
        #expect(min(abs(off), seeded.period - abs(off)) < Fixtures.rate / BeatMel.framesPerSecond, "\(seeded) against \(unseeded)")
    }

    @Test func keepsTheOnsetsPlanWhenTheModelHearsNoBeat() async throws {
        let late = Late(hears: false)
        defer { late.release() }
        let playback = try await plannedBlend(try stretched(), tracker: late).playback
        let kept = await playback.state { Kept($0.plan?.mixer) }
        late.release()
        await answers(playback)
        let left = await playback.state { engine in kept.value.map { $0 === engine.plan?.mixer } == true }
        #expect(left, "the onsets' plan stands")
    }

    @Test func leavesABlendUnderWayAsPlannedOnTheOnsets() async throws {
        let late = Late()
        defer { late.release() }
        let files = try stretched()
        let planned = try await plannedBlend(files, tracker: late)
        let blend = await played(planned, to: planned.start)
        try #require(await blend.playback.state { $0.fade != nil && $0.producing?.deck != nil }, "mid blend")
        late.release()
        await answers(blend.playback)
        let modelled = await blend.playback.state { $0.fade?.from.analyses.predicted(.tail) == true }
        #expect(modelled, "the answer still kept")
        // The model's beats come too late to move it, so it hands back where the onsets planned
        expectHandedBack(await playedOut(blend), try await decodedStretchedTwo(), blend)
    }

    /// Waits for every window asked of the beat model to be answered
    private func answers(_ playback: OfflinePlayback) async {
        let asks = await playback.state { engine in [engine.producing, engine.next, engine.fade?.from].flatMap { $0?.beatTasks ?? [] } }
        for ask in asks { await ask.value }
    }

    /// Without a vocal reader, neither window can claim the track is instrumental.
    private func expectHeard(_ playback: OfflinePlayback) async {
        let heard = await playback.state { [$0.producing?.analyses.tail?.analysis, $0.next?.analyses.intro] }
        #expect(heard.allSatisfy { $0?.tone != nil && $0?.voice == nil }, "\(heard)")
    }

    @Test func keepsAnEmptyWindowOutOfEverySave() async throws {
        let files = ["one": try Fixtures.opusWebM(clicks(120, seconds: 2))]
        let (plain, saves) = (try AudioItem.fixture("one", in: files), Saves())
        let item = AudioItem(
            id: plain.id, url: plain.url, headers: [:], contentLength: plain.contentLength, cacheKey: plain.cacheKey, loudnessDB: 0,
            refresh: plain.refresh, analysed: { analyses in saves.kept.withLock { $0.append(analyses) } }
        )
        let playback = OfflinePlayback(files: files)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.1)
        let intro = metered(clicks(120, from: 0, for: 1))
        let kept = await playback.state { engine -> Bool in
            guard let track = engine.producing, let rate = track.sampleRate else { return false }
            track.foundEnd = 48_000
            track.beatAsks[.tail] = Track.BeatAsk(meter: Automix.Meter(rate: rate, frames: 0), frames: 0, tone: nil, start: 0)
            track.answered(.tail, seed: nil, modelled: false)
            track.beatAsks[.intro] = Track.BeatAsk(meter: intro.meter, frames: intro.meter.frames, tone: nil, start: 0)
            track.answered(.intro, seed: nil, modelled: false)
            return track.analyses.tail != nil
        }
        let saved = saves.kept.withLock { $0 }
        #expect(kept, "kept for this play alone")
        #expect(saved.count == 1 && saved.first?.intro != nil && saved.first?.tail == nil, "left out of the intro's save, \(saved)")
    }

    @Test func leavesACancelledTracksAskUnanswered() async throws {
        let files = try stretched()
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        playback.engine.send { $0.beatTracker = Silent() }
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .automix, session: 1) }
        for _ in 0..<300 {
            guard await playback.state({ $0.producing?.beatTasks.isEmpty != false }) else { break }
            _ = await playback.render(seconds: 0.1)
        }
        let asks = await playback.state { engine in
            let tasks = engine.producing?.beatTasks ?? []
            engine.producing?.cancel()
            return tasks
        }
        try #require(!asks.isEmpty, "the tail asked")
        for ask in asks { await ask.value }
        let cleared = await playback.state { $0.producing?.analyses.predicted(.tail) == false && $0.producing?.beatAsks.isEmpty == true }
        #expect(cleared, "the cancelled prediction released its inputs without recording a result")
    }

    @Test func dropsAnAnswerFromBeforeTheBeatsWereReset() async throws {
        let files = try stretched()
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        playback.engine.send { $0.beatTracker = Silent() }
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .automix, session: 1) }
        for _ in 0..<300 {
            guard await playback.state({ $0.producing?.beatTasks.isEmpty != false }) else { break }
            _ = await playback.render(seconds: 0.1)
        }
        let asks = await playback.state { engine -> [Task<Void, Never>] in
            guard let track = engine.producing, let rate = track.sampleRate else { return [] }
            let tasks = track.beatTasks
            track.resetBeats()
            // As the new model's replan would ask
            track.beatAsks[.tail] = Track.BeatAsk(meter: Automix.Meter(rate: rate, frames: 0), frames: 0, voice: nil, tone: nil, start: 0)
            return tasks
        }
        try #require(!asks.isEmpty, "the tail asked")
        for ask in asks { await ask.value }
        let kept = await playback.state { $0.producing?.beatAsks[.tail] != nil && $0.producing?.analyses.predicted(.tail) == false }
        #expect(kept, "the new ask stands and the old model's answer is not kept")
    }

    @Test func refreshesUnmodelledAnalysesWhenBeatModelArrivesBeforePlanning() async throws {
        let files = try stretched()
        let plain = try AudioItem.fixture("one", in: files)
        var cached = AutomixAnalyses()
        cached.tail = .init(end: Int64(60 * Fixtures.rate), analysis: analysed(clicks(120, from: 0.125, for: 30)))
        let one = AudioItem(
            id: plain.id, url: plain.url, headers: [:], contentLength: plain.contentLength, cacheKey: plain.cacheKey,
            loudnessDB: 0, refresh: plain.refresh, analyses: cached
        )
        let playback = OfflinePlayback(files: files)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.1)
        let (before, availableForUpgrade) = await playback.state { engine in
            let hadTail = engine.producing?.analyses.tail != nil
            engine.setBeatTracker(BeatTracker(url: URL(filePath: "/nonexistent-beat-model")))
            let canUpgrade = engine.producing?.models(for: .tail, tracker: engine.beatTracker != nil, reader: nil).beats == true
            return (hadTail, canUpgrade && engine.producing?.analyses.tail != nil)
        }
        #expect(before && availableForUpgrade, "keep the tail while the new tracker improves it")
    }
}
