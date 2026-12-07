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
    func seed(_ mel: [Float]) async throws -> Automix.Seed? {
        try await Task.sleep(for: .seconds(3_600))
        return nil
    }
}

/// A beat model that answers at once and hears no steady beat
private final class Beatless: BeatTracking {
    func seed(_ mel: [Float]) async throws -> Automix.Seed? { nil }
}

extension PlaybackEngineTests {
    private func modelFiles() throws -> [String: Data] {
        ["one": try Fixtures.opusWebM(clicks(120, seconds: 40)), "two": try Fixtures.opusWebM(clicks(123, seconds: 15))]
    }

    @Test func blendsAsWithoutTheModelWhenItRunsOutOfTime() async throws {
        let files = try modelFiles()
        let alone = try await plannedVarispeed(files)
        await expectHeard(alone.playback)
        let waited = try await plannedVarispeed(files, tracker: Silent())
        #expect(waited.output.count > alone.output.count, "planned once waiting ran out")
        #expect(
            [waited.start, waited.length] == [alone.start, alone.length] && waited.curve.speed == alone.curve.speed
                && waited.curve.ramp == alone.curve.ramp,
            "the same blend from the onsets alone, the model's longer windows aside"
        )
        let kept = await waited.playback.state {
            $0.producing?.beatAsks[.tail]?.unseeded != nil && $0.next?.beatAsks[.intro]?.unseeded != nil
        }
        #expect(kept, "each window's onsets analysed once while the model is still asked")
    }

    @Test func keepsTheModelsAnswerInTime() async throws {
        let answered = try await plannedVarispeed(try modelFiles(), tracker: Beatless())
        let modelled = await answered.playback.state {
            $0.producing?.analyses.fresh(modelling: true)?.tail != nil && $0.next?.analyses.fresh(modelling: true)?.intro != nil
        }
        #expect(modelled, "both windows kept as the model's")
        await expectHeard(answered.playback)
    }

    /// Both windows kept with a tone and no voice heard in clicks
    private func expectHeard(_ playback: OfflinePlayback) async {
        let heard = await playback.state { [$0.producing?.analyses.tail?.analysis, $0.next?.analyses.intro] }
        #expect(heard.allSatisfy { $0?.tone != nil && $0?.voice == .unsung }, "\(heard)")
    }

    @Test func keepsAWindowNotHeardOutOfEverySave() async throws {
        let files = ["one": try Fixtures.opusWebM(clicks(120, seconds: 2))]
        let (plain, saves) = (try AudioItem.fixture("one", in: files), Saves())
        let item = AudioItem(
            id: plain.id, url: plain.url, headers: [:], contentLength: plain.contentLength, cacheKey: plain.cacheKey, loudnessDB: 0,
            refresh: plain.refresh, analysed: { analyses in saves.kept.withLock { $0.append(analyses) } }
        )
        let playback = OfflinePlayback(files: files)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.1)
        // The classifier cannot be made to fail, so the tail's ask says it did
        let (unsaved, kept) = await playback.state { engine -> (Set<AutomixAnalyses.Window>, Bool) in
            guard let track = engine.producing, let rate = track.sampleRate else { return ([], false) }
            track.foundEnd = 48_000
            for (window, heard) in [(AutomixAnalyses.Window.tail, false), (.intro, true)] {
                track.beatAsks[window] = Track.BeatAsk(meter: Automix.Meter(rate: rate, frames: 0), frames: 0, voice: nil, tone: nil, heard: heard, start: 0)
                track.answered(window, seed: nil, modelled: false)
            }
            return (track.unsaved, track.analyses.tail != nil)
        }
        let saved = saves.kept.withLock { $0 }
        #expect(unsaved == [.tail] && kept, "kept for this play alone")
        #expect(saved.count == 1 && saved.first?.intro != nil && saved.first?.tail == nil, "left out of the intro's save, \(saved)")
    }

    @Test func leavesACancelledTracksAskUnanswered() async throws {
        let files = try modelFiles()
        let playback = OfflinePlayback(files: files)
        let one = try AudioItem.fixture("one", in: files)
        let two = try AudioItem.fixture("two", in: files)
        playback.engine.send { $0.beatTracker = Silent() }
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .automix, session: 1) }
        for _ in 0..<300 where await playback.state({ $0.producing?.beatTasks.isEmpty != false }) {
            _ = await playback.render(seconds: 0.1)
        }
        let asks = await playback.state { engine in
            let tasks = engine.producing?.beatTasks ?? []
            engine.producing?.cancel()
            return tasks
        }
        try #require(!asks.isEmpty, "the tail asked")
        for ask in asks { await ask.value }
        let untouched = await playback.state { $0.producing?.analyses.tail == nil && $0.producing?.beatAsks[.tail] != nil }
        #expect(untouched, "nothing analysed or kept for a track gone")
    }
}
