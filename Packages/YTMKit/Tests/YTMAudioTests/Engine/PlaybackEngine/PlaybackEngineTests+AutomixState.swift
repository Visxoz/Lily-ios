import Foundation
import Testing
@testable import YTMAudio

/// What a view showing Automix is told, as each blend is planned, heard and left
extension PlaybackEngineTests {
    private enum Kind { case none, waiting, unmixed, planned, blending }

    private static func kind(_ state: AutomixState?) -> Kind {
        switch state?.stage {
        case nil: .none
        case .waiting: .waiting
        case .unmixed: .unmixed
        case .planned: .planned
        case .blending: .blending
        }
    }

    private static func planned(_ state: AutomixState?) -> AutomixState.Blend? {
        if case .planned(let blend) = state?.stage { blend } else { nil }
    }

    private static func blending(_ state: AutomixState?) -> AutomixState.Blend? {
        if case .blending(let blend) = state?.stage { blend } else { nil }
    }

    /// Within a tenth of a beat of one
    private func onBeat(_ phase: Double?) -> Bool {
        phase.map { min($0, 1 - $0) < 0.1 } == true
    }

    private func close(_ found: Double?, _ expected: Double, within tolerance: Double = 0.5) -> Bool {
        found.map { abs($0 - expected) < tolerance } == true
    }

    private func heardBlend() async throws -> Blend {
        let planned = try await plannedBlend(stretched(), cachedAnalyses: true)
        let blend = await played(planned, to: planned.start + 9_600)
        try #require(await blend.playback.state { Self.kind($0.automixState) == .blending }, "mid blend")
        return blend
    }

    @Test func tellsBothTemposAndTheStartOnceABlendIsPlanned() async throws {
        let planned = try await plannedBlend(stretched(), cachedAnalyses: true)
        let state = try #require(await planned.playback.state { $0.automixState })
        #expect(state.id == "one")
        #expect(close(state.bpm, 120) && close(state.nextBPM, 126))
        let blend = try #require(Self.planned(state))
        #expect(close(blend.start, Double(planned.start) / Fixtures.rate, within: 0.001))
        #expect(close(blend.seconds, Double(planned.length) / Fixtures.rate, within: 0.001))
        #expect(blend.synced)
        let (opening, ending) = (blend.bpm(at: 0), blend.bpm(at: 1))
        #expect(close(opening.outgoing, 120) && close(opening.incoming, 120), "both at the outgoing's tempo")
        #expect(close(ending.outgoing, 126) && close(ending.incoming, 126), "both at the incoming's")
        #expect(onBeat(blend.outgoing?.phase(at: 40.125)) && !onBeat(blend.outgoing?.phase(at: 40.375)))
        #expect(blend.outgoing?.phase(at: 5) == nil, "never read, so not guessed")
    }

    @Test func followsABlendFromItsPlanToItsEnd() async throws {
        let planned = try await plannedBlend(stretched(), cachedAnalyses: true)
        planned.playback.engine.send { $0.reportsAutomix = true }
        let scheduled = await played(planned, to: planned.start - 48_000)
        #expect(await scheduled.playback.state { $0.fade != nil && Self.kind($0.automixState) == .planned }, "mixed ahead, not heard yet")
        let middle = await played(scheduled, to: planned.start + planned.length / 2)
        let (state, sample, time) = await middle.playback.state { engine in
            engine.pinClock()
            return (engine.automixState, engine.graph.renderedSample()?.sample, engine.clock.position(at: 0))
        }
        let blend = try #require(Self.blending(state))
        #expect(state?.id == "two")
        let rendered = try #require(sample) - Int64(planned.start)
        #expect(close(blend.progress(at: time), Double(rendered) / Double(planned.length), within: 0.01))
        #expect(blend.progress(at: 0) == 0 && blend.progress(at: 40) == 1)
        #expect(onBeat(blend.incoming?.phase(at: 0.125 + 10 * 60 / 126)))
        let outgoing = try #require(blend.phase(at: time).outgoing)
        let incoming = try #require(blend.phase(at: time).incoming)
        #expect(onBeat(abs(outgoing - incoming)), "both songs' beats fall together")
        _ = await playedOut(middle)
        _ = await middle.playback.render(seconds: 0.1)
        let events = middle.playback.events
        let kinds = events.reduce(into: [Kind]()) { kinds, event in
            if case .automix(let state) = event, kinds.last != Self.kind(state) { kinds.append(Self.kind(state)) }
        }
        #expect(kinds == [.planned, .blending, .waiting, .none])
        let told = events.filter { if case .automix = $0 { true } else { false } }
        #expect(zip(told, told.dropFirst()).allSatisfy { $0 != $1 }, "each told once")
        let crossed = try #require(events.firstIndex(of: .advanced(id: "two")))
        if case .automix(let state) = events[crossed + 1] {
            #expect(Self.kind(state) == .blending, "told as the incoming is first heard")
        } else {
            Issue.record("nothing told at the crossing")
        }
    }

    @Test func sendsNothingWhileNoViewShowsIt() async throws {
        let blend = try await heardBlend()
        let told = blend.playback.events.contains { if case .automix = $0 { true } else { false } }
        #expect(!told)
    }

    @Test func aSeekMidBlendLeavesNoBlendToShow() async throws {
        let state = try await heardBlend().playback.state { engine in
            engine.seek(to: 5, session: 1)
            return engine.automixState
        }
        #expect(state?.id == "two" && Self.kind(state) == .waiting)
    }

    @Test func aSeekBeforeTheBlendIsHeardStaysOnTheOutgoing() async throws {
        let planned = try await plannedBlend(stretched(), cachedAnalyses: true)
        let state = await played(planned, to: planned.start - 48_000).playback.state { engine in
            engine.seek(to: 10, session: 1)
            return engine.automixState
        }
        #expect(state?.id == "one" && state?.nextBPM == nil && Self.kind(state) == .waiting)
    }

    @Test func aSkipMidBlendShowsTheNewSongAlone() async throws {
        let three = try AudioItem.fixture("three", length: 1_000)
        let state = try await heardBlend().playback.state { engine in
            engine.play(three, from: 0, paused: false, blending: true, session: 2)
            return engine.automixState
        }
        #expect(state == AutomixState(id: "three", bpm: nil, nextBPM: nil, stage: .waiting))
    }

    @Test(arguments: [Transition.gapless, .crossfade(4, .equalPower)])
    func saysSoWhenTheNextIsNotMixed(transition: Transition) async throws {
        let (playback, _, one, two) = try OfflinePlayback.pair(first, first)
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        let state = await playback.state { engine in
            engine.setNext(two, transition, session: 1)
            return engine.automixState
        }
        #expect(state == AutomixState(id: "one", bpm: nil, nextBPM: nil, stage: .unmixed))
    }

    @Test func givesNoTempoToSongsWithoutABeat() async throws {
        let (playback, _, one, two) = try OfflinePlayback.pair(
            Fixtures.noise(frames: 480_000, seed: 1), Fixtures.noise(frames: 336_000, seed: 2)
        )
        playback.engine.send { $0.play(one, from: 0, paused: false, session: 1) }
        playback.engine.send { $0.setNext(two, .automix, session: 1) }
        for _ in 0..<60 {
            guard await playback.state({ $0.plan == nil }) else { break }
            _ = await playback.render(seconds: 0.1)
        }
        let state = await playback.state { $0.automixState }
        let blend = try #require(Self.planned(state))
        #expect(!blend.synced && blend.outgoing == nil && blend.incoming == nil)
        #expect(state?.bpm == nil && state?.nextBPM == nil)
    }
}
