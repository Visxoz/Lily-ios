import Testing
@testable import YTMAudio

struct ModelPriorityTests {
    @Test(arguments: [true, false])
    func aSkipKeepsOnlyTheFinishedModel(musicFirst: Bool) async throws {
        let (playback, _, item) = try OfflinePlayback.single(clicks(120, seconds: 2))
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.1)
        let window = metered(clicks(120, from: 0.125, for: 8))
        let cues = try #require(MusicCues(seconds: 8, vocals: [1..<2], bass: [], drums: [], phrases: [], detail: .singing))
        let kept = await playback.state { engine -> AutomixAnalyses? in
            guard let track = engine.producing else { return nil }
            track.beatAsks[.intro] = Track.BeatAsk(
                meter: window.meter, frames: window.meter.frames, voice: nil, tone: nil, start: 0,
                waitingForMusic: true, waitingForBeat: true
            )
            if musicFirst {
                track.heardMusic(.intro, reading: MusicReading(cues: cues, seed: nil))
            } else {
                track.answered(.intro, seed: nil, modelled: true)
            }
            track.cancel()
            #expect(track.beatAsks.isEmpty)
            return track.analyses
        }
        let analyses = try #require(kept)
        #expect(analyses.intro != nil && analyses.predicted(.intro) == !musicFirst)
        #expect(analyses.intro?.cues == (musicFirst ? cues : nil))
    }

    @Test func borrowsOnlyABarThatAgreesAcrossTheWholeScan() {
        let beat = Automix.Beats(period: 500, first: 40, downbeat: nil, source: .beatThis)
        let bar = Automix.Beats(period: 500.2, first: 43, downbeat: 1_043.4, source: .music)
        for answer in [beat.combining(bar, frames: 30_000), bar.combining(beat, frames: 30_000)] {
            #expect(answer.period == beat.period && answer.first == beat.first)
            #expect(answer.source == .beatThis && answer.downbeat == 1_040)
        }
        let drift = Automix.Beats(period: 502, first: 40, downbeat: 40, source: .music)
        let offbeat = Automix.Beats(period: 500, first: 290, downbeat: 290, source: .music)
        #expect(beat.combining(drift, frames: 30_000) == beat)
        #expect(beat.combining(offbeat, frames: 30_000) == beat)
    }

    @Test(arguments: [true, false])
    func prefersTheDownloadedGridAndKeepsTheMusicCues(musicFirst: Bool) async throws {
        let (playback, _, item) = try OfflinePlayback.single(clicks(144, seconds: 2))
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.render(seconds: 0.1)

        // Neither prediction matches the clicks, so a fallback to the onsets is visible too.
        let window = metered(clicks(144, from: 0.125, for: 8))
        let cues = try #require(MusicCues(seconds: 8, vocals: [1..<3], bass: [3..<7], drums: [], phrases: [4]))
        let music = MusicReading(cues: cues, seed: Automix.seed(times: Array(stride(from: 0.125, to: 8, by: 0.625)), downbeats: []))
        let beat = try #require(Automix.seed(times: Array(stride(from: 0.125, to: 8, by: 0.5)), downbeats: []))
        // A successful prediction without a grid is reusable. A failed prediction needs a retry.
        let answers: [(Automix.Seed?, Bool, MusicReading?, Double)] = [
            (beat, true, music, 120), (nil, true, music, 96), (nil, false, music, 96), (beat, true, nil, 120),
        ]
        for (seed, modelled, reading, bpm) in answers {
            let kept = await playback.state { engine -> AutomixAnalyses? in
                guard let track = engine.producing else { return nil }
                track.analyses = AutomixAnalyses()
                track.beatAsks[.intro] = Track.BeatAsk(
                    meter: window.meter, frames: window.meter.frames, voice: nil, tone: nil, start: 0,
                    waitingForMusic: true, waitingForBeat: true
                )
                if musicFirst {
                    track.heardMusic(.intro, reading: reading)
                } else {
                    track.answered(.intro, seed: seed, modelled: modelled)
                }
                #expect(track.analyses.intro == nil)
                // A deadline can force a provisional plan between the two replies.
                let provisional = track.intro(frames: Int64(window.meter.frames), modelling: false, music: nil)
                #expect(provisional != nil)
                if musicFirst {
                    track.answered(.intro, seed: seed, modelled: modelled)
                } else {
                    track.heardMusic(.intro, reading: reading)
                }
                #expect(track.beatAsks[.intro] == nil)
                return track.analyses
            }
            let analyses = try #require(kept)
            let intro = try #require(analyses.intro)
            let grid = try #require(intro.beats)
            #expect(abs(tempo(grid) - bpm) < 0.001)
            #expect(grid.source == (seed == nil ? .music : .beatThis))
            #expect(intro.cues == reading?.cues)
            let voice: Automix.Voice? = reading == nil ? nil : .sung(first: Fixtures.rate, last: 3 * Fixtures.rate)
            #expect(intro.voice == voice)
            #expect(analyses.predicted(.intro) == modelled)
        }
    }
}
