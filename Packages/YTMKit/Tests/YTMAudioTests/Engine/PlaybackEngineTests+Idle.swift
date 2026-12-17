import AVFoundation
import Synchronization
import Testing
@testable import YTMAudio

extension PlaybackEngineTests {
    @Test func oneProgressUpdateASecondFromAlreadyRenderedBuffers() {
        let start = ContinuousClock.now
        let sessions = Mutex([UInt64]())
        var progress = PlaybackEngine.Progress(next: start + .seconds(1)) { session, _ in
            sessions.withLock { $0.append(session) }
        }
        for i in 1...120 {
            let jitter = i % 3 == 0 ? -20 : 20
            progress.rendered(session: 1, id: "a", at: start + .milliseconds(500 * i + jitter))
        }
        for _ in 0..<6 {
            progress.rendered(session: 2, id: "b", at: start + .seconds(75))
        }
        let sent = sessions.withLock { $0 }
        #expect(sent == Array(repeating: 1, count: 60) + [2])
    }

    @Test func aPendingPauseCannotExtendTheDrainAfterAStop() async throws {
        let playback = OfflinePlayback(files: [:])
        await playback.state { engine in
            engine.prepare()
            engine.pauseRamp = .milliseconds(5)
            engine.pause()
            engine.stop(session: 1)
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await playback.state { !$0.graph.engine.isRunning })
    }

    @Test func aFinishedQueueLetsTheDeviceSleep() async throws {
        let (playback, _, item) = try OfflinePlayback.single(first)
        playback.engine.send { $0.play(item, from: 0, paused: false, session: 1) }
        _ = await playback.heard(seconds: 1.5)
        #expect(playback.events.last == .finished)
        let draining = await playback.state { engine in
            engine.stop(session: 2)
            return engine.graph.engine.isRunning
        }
        #expect(draining, "the last buffer still gets to the device")
        for _ in 0..<250 {
            if await playback.state({ !$0.graph.engine.isRunning }) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("the stopped player kept rendering silence")
    }

    @Test func aNewPlayCancelsTheOldDrain() async throws {
        let (playback, file, item) = try OfflinePlayback.single(first)
        await playback.state { engine in
            engine.prepare()
            engine.stop(session: 1)
            engine.play(item, from: 0, paused: false, session: 2)
        }
        try await Task.sleep(for: .milliseconds(200))
        let output = await playback.heard(seconds: 0.5)
        let decoded = try DecodableFile(file).decode()
        expectSame(output[4_800..<24_000], decoded[4_800...], "the replacement plays straight through")
    }

    @Test func keepsTheOutputWhileWaitingForMusic() async {
        let playback = OfflinePlayback(files: [:])
        let running = await playback.outputRunning(after: .milliseconds(200)) { engine in
            engine.prepare()
            engine.stop(session: 1, output: .waitingForMusic)
        }
        #expect(running)
    }

    @Test func theOutputWaitsForTheEqualiserEvenWhenJustSwitchedOff() async {
        let playback = OfflinePlayback(files: [:])
        let (plain, on, off) = await playback.state { engine in
            let graph = engine.graph
            graph.setEqualiser(enabled: true, gains: [0])
            let plain = graph.drainDelay
            graph.setEqualiser(enabled: true, gains: [12])
            let on = graph.drainDelay
            graph.setEqualiser(enabled: false, gains: [12])
            return (plain, on, graph.drainDelay)
        }
        guard case .milliseconds(let short) = plain, case .milliseconds(let long) = on else {
            Issue.record("unexpected drain time")
            return
        }
        #expect(long - short >= Int(AudioGraph.equaliserTail * 1_000))
        #expect(off == on)
    }

    @Test func leavesRoomForReverbAndTimePitch() async {
        let playback = OfflinePlayback(files: [:])
        let (plain, slower, wet, dry) = await playback.state { engine in
            let graph = engine.graph
            let plain = graph.drainDelay
            _ = graph.setSpeed(0.5)
            let slower = graph.drainDelay
            _ = graph.setReverb(.largeHall)
            let wet = graph.drainDelay
            graph.setReverbMix(0)
            return (plain, slower, wet, graph.drainDelay)
        }
        #expect(dry == slower)
        guard case .milliseconds(let fast) = plain, case .milliseconds(let slow) = slower,
              case .milliseconds(let reverb) = wet else {
            Issue.record("unexpected drain time")
            return
        }
        #expect(slow - fast >= 169, "time pitch holds about 85 ms of song time")
        #expect(reverb - slow >= Int(AudioGraph.reverbTail * 1_000) && reverb < 30_000, "bounded tail rather than the 30 s idle cap")
    }

    @Test func aFinishedTrackStopsOutputWithoutAnExplicitStop() async throws {
        let (playback, _, item) = try OfflinePlayback.single(first)
        playback.engine.send { engine in
            engine.finishGrace = .milliseconds(80)
            engine.play(item, from: 0, paused: false, session: 1)
        }
        _ = await playback.heard(seconds: 1.1)
        #expect(playback.events.last == .finished)
        for _ in 0..<250 {
            if await playback.state({ !$0.graph.engine.isRunning }) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("the finished player kept the output running without stop()")
    }

    @Test func detachesOptionalEffectNodesWhenDisabled() async {
        let playback = OfflinePlayback(files: [:])
        let counts = await playback.state { engine -> (base: Int, withBoth: Int, afterDisable: Int) in
            let graph = engine.graph
            let base = graph.engine.attachedNodes.count
            _ = graph.setSpeed(1.25)
            _ = graph.setReverb(.mediumRoom)
            let withBoth = graph.engine.attachedNodes.count
            _ = graph.setSpeed(1)
            _ = graph.setReverb(nil)
            return (base, withBoth, graph.engine.attachedNodes.count)
        }
        #expect(counts.withBoth == counts.base + 2)
        #expect(counts.afterDisable == counts.base, "time-pitch and reverb detached once disabled")
    }
}
