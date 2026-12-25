import Foundation
import Synchronization
import Testing
@testable import YTMAudio

/// Wait for the reader itself, as a busy Mac can take a while to start the analysis.
private struct MusicGate: Sendable {
    private let entered = AsyncStream<Never>.makeStream()
    private let released = AsyncStream<Never>.makeStream()

    func wait() async {
        entered.continuation.finish()
        for await _ in released.stream {}
    }

    func waitUntilEntered() async {
        for await _ in entered.stream {}
    }

    func release() {
        released.continuation.finish()
    }
}

/// Hears singing and a 96 BPM beat, distinct from either click track.
private final class MusicProbe: MusicReadingSource, BeatTracking {
    private let level = Mutex(MusicCues.Detail.phrases)
    var detail: MusicCues.Detail {
        get { level.withLock { $0 } }
        set { level.withLock { $0 = newValue } }
    }
    private let predictions = Mutex(0)
    private let preparations = Mutex(0)
    var warmups: Int { preparations.withLock { $0 } }

    func prepare() async -> Bool {
        preparations.withLock { $0 += 1 }
        return true
    }

    let processors = Mutex<[Bool]>([])
    private let firstBeatOnly: Bool
    private struct Unavailable: Error {}
    private let failing: Mutex<Bool>
    var fails: Bool {
        get { failing.withLock { $0 } }
        set { failing.withLock { $0 = newValue } }
    }
    private let gate: MusicGate?
    private let calls = Mutex(0)
    private let cancelled = Mutex(false)
    private let writes = Mutex(0)
    var saves: Int { writes.withLock { $0 } }
    private let saved = Mutex<[String: AutomixAnalyses]>([:])

    init(fails: Bool = false, gate: MusicGate? = nil, firstBeatOnly: Bool = false) {
        failing = Mutex(fails)
        self.gate = gate
        self.firstBeatOnly = firstBeatOnly
    }

    var reads: Int { calls.withLock { $0 } }
    var beats: Int { predictions.withLock { $0 } }
    var held: Bool { gate != nil }
    var wasCancelled: Bool { cancelled.withLock { $0 } }

    func seed(_ mel: [Float], cpuOnly: @Sendable () -> Bool) async throws -> Automix.Seed? {
        processors.withLock { $0.append(cpuOnly()) }
        let first = predictions.withLock { count in
            count += 1
            return count == 1
        }
        if firstBeatOnly && !first { return nil }
        return Automix.seed(times: Array(stride(from: 0.125, to: 30, by: 0.5)), downbeats: [])
    }

    func read(_ mono: [Float], rate: Double, rhythm: Bool) async throws -> MusicReading {
        await withTaskCancellationHandler {
            calls.withLock { $0 += 1 }
            if let gate {
                // A framework session can take a while to acknowledge cancellation.
                await Task { await gate.wait() }.value
            } else {
                await Task.yield()
            }
        } onCancel: {
            self.cancelled.withLock { $0 = true }
        }
        try Task.checkCancellation()
        if fails { throw Unavailable() }
        let seconds = Double(mono.count) / rate
        let audible = mono.contains { abs($0) > 0.1 }
        #expect(rate == Fixtures.rate && (29.9...34.1).contains(seconds) && audible)
        let full = detail == .phrases
        let cues = MusicCues(
            seconds: seconds, vocals: [2..<4, 8..<10], bass: [0..<12], drums: [1..<15],
            phrases: full ? [5, 15] : [], detail: detail
        )
        let times = Array(stride(from: 0.125, to: seconds, by: 0.625))
        return MusicReading(cues: try #require(cues), seed: full && rhythm ? Automix.seed(times: times, downbeats: []) : nil)
    }

    /// Only analyses handed back by the engine reach the next play.
    func item(_ name: String, in files: [String: Data]) throws -> AudioItem {
        try PlaybackEngineTests.fixture(name, in: files, analyses: saved.withLock { $0[name] }) { [self] analysis in
            saved.withLock { $0[name] = analysis }
            writes.withLock { $0 += 1 }
        }
    }
}

private final class VocalProbe: VocalReadingSource {
    let wantsStereo: Bool
    private struct Unavailable: Error {}
    private let calls = Mutex(0)
    private let fails: Bool
    private let gate: MusicGate?
    private let stereo: Bool
    private let provisional: Bool

    init(fails: Bool = false, gate: MusicGate? = nil, stereo: Bool = true, wantsStereo: Bool = true, provisional: Bool = false) {
        self.provisional = provisional
        self.stereo = stereo
        self.wantsStereo = wantsStereo
        self.fails = fails
        self.gate = gate
    }

    var reads: Int { calls.withLock { $0 } }
    var held: Bool { gate != nil }

    func read(_ audio: VocalAudio) async throws -> MusicReading {
        calls.withLock { $0 += 1 }
        let seconds = Double(audio.mono.count) / audio.rate
        #expect(audio.rate == Fixtures.rate && (29.9...34.1).contains(seconds))
        #expect(audio.side?.count == (stereo ? audio.mono.count : nil))
        #expect(audio.mono.contains { abs($0) > 0.1 })
        await gate?.wait()
        try Task.checkCancellation()
        if fails { throw Unavailable() }
        let cues = MusicCues(
            seconds: seconds, vocals: [2..<4, 8..<10], bass: [], drums: [], phrases: [], detail: wantsStereo && !provisional ? .singing : .provisional
        )
        return MusicReading(cues: try #require(cues), seed: nil)
    }
}

extension PlaybackEngineTests {
    @Test func aBackgroundLaunchDefersBeatWarmUpUntilTheFirstActiveScene() async throws {
        let playback = OfflinePlayback(files: [:])
        let tracker = MusicProbe()
        let removed = MusicProbe()
        let task = await playback.state { engine in
            engine.setAutomixInBackground(true)
            engine.setBeatTracker(removed)
            #expect(engine.beatPrepareTask == nil)
            engine.setBeatTracker(tracker)
            #expect(engine.beatPrepareTask == nil)
            engine.setAutomixInBackground(false)
            return engine.beatPrepareTask
        }
        let warmup = try #require(task)
        await warmup.value
        #expect(removed.warmups == 0 && tracker.warmups == 1)
        let pending = await playback.state { engine in
            engine.setAutomixInBackground(true)
            engine.setAutomixInBackground(false)
            return engine.beatPrepareTask != nil
        }
        #expect(!pending && tracker.warmups == 1)
    }

    @Test func addingVocalsKeepsTheCurrentTrackerAndRemovalFreesBoth() async {
        let playback = OfflinePlayback(files: [:])
        let tracker = MusicProbe()
        await playback.state { engine in
            engine.setAutomixInBackground(true)
            engine.beatTracker = tracker
            let folder = URL.temporaryDirectory
            let beats = folder.appending(path: "beat.mlmodelc")
            let previous: AudioPlayer.ModelFiles = (beats, nil, nil)
            let updated: AudioPlayer.ModelFiles = (beats, folder.appending(path: "events"), folder.appending(path: "vocals"))
            #expect(engine.singingReader == nil)
            engine.useAutomixModels(updated, replacing: previous)
            #expect(engine.beatTracker === tracker && engine.singingReader != nil)
            engine.useAutomixModels((nil, nil, nil), replacing: updated)
            #expect(engine.beatTracker == nil && engine.singingReader == nil)
        }
    }

    private func musicBlend(
        _ reader: MusicProbe, beatModel: Bool = false, background: Bool = false, singing: VocalProbe? = nil,
        allowModels: Bool = true, from seconds: Double = 0
    ) async throws -> OfflinePlayback {
        let files = try stretched()
        let playback = OfflinePlayback(files: files)
        let one = try reader.item("one", in: files)
        let two = try reader.item("two", in: files)
        playback.engine.send { engine in
            engine.modelWorkAllowed = { allowModels }
            engine.musicReader = reader
            engine.singingReader = singing
            engine.setAutomixInBackground(background)
            if beatModel { engine.beatTracker = reader }
            engine.play(one, from: seconds, paused: false, session: 1)
            engine.setNext(two, .automix, session: 1)
        }
        for _ in 0..<300 {
            // Offline rendering can otherwise race through 30 seconds before a utility task gets a turn.
            let (planned, pending) = await playback.state { engine in
                var pending: [Task<Void, Never>] = []
                for track in [engine.producing, engine.next].compactMap(\.self) where !track.beatAsks.isEmpty {
                    if !reader.held, singing?.held != true, let task = track.musicTask { pending.append(task) }
                    pending += track.beatTasks
                }
                return (engine.plan != nil, pending)
            }
            for task in pending { await task.value }
            if planned { break }
            _ = await playback.render(seconds: 0.1)
        }
        try #require(await playback.state { ($0.plan?.length ?? 0) > 0 })
        return playback
    }

    @Test(arguments: [true, false])
    func keepsOutOfPhaseStereoAfterTheBeatModelsLeadIn(stereo: Bool) async throws {
        let (file, left) = try Fixtures.lossless(frames: 60_000, bits: 16, rate: 44_100)
        let playback = OfflinePlayback(files: ["one": file])
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.play(item, from: 0, paused: true, session: 1) }
        await playback.state { $0.producing?.download }?.value
        let window = await playback.state { engine -> VocalAudio? in
            guard let track = engine.producing else { return nil }
            _ = track.tail(limit: 0, frames: 44_100, modelling: true, music: stereo ? .singing : .provisional)
            #expect(track.beatAsks[.tail]?.mel?.contains(where: { $0 > 0 }) == true)
            return track.beatAsks[.tail]?.samples
        }
        let audio = try #require(window)
        let late = await audio.meter()
        #expect(late.analysis(frames: audio.mono.count, seed: nil, voice: nil, tone: nil).hasEnergy)
        #expect(audio.rate == 44_100 && audio.mono.count == 44_100)
        let expected = Array(left.suffix(44_100))
        #expect(audio.detectionMix == expected)
        if stereo {
            #expect(audio.mono.allSatisfy { $0 == 0 })
            #expect(audio.side == expected)
        } else {
            #expect(audio.side == nil)
        }
    }

    @Test(arguments: [true, false])
    func usesOnlyCPUModelsWhileLockedAndReusesBothWindows(beatModel: Bool) async throws {
        let reader = MusicProbe(), vocals = VocalProbe()
        let playback = try await musicBlend(reader, beatModel: beatModel, background: true, singing: vocals)
        let locked = await playback.state { [$0.producing?.analyses.tail?.analysis, $0.next?.analyses.intro] }
        for analysis in locked {
            if beatModel { #expect(analysis?.beats?.source == .beatThis) }
            #expect(analysis?.cues?.detail == .singing)
        }
        _ = try await musicBlend(reader, beatModel: beatModel, background: true, singing: vocals)
        #expect(reader.reads == 0 && vocals.reads == 2)
        #expect(reader.processors.withLock { $0 } == (beatModel ? [true, true] : []))
        let monoUpgrade = await playback.state { engine in
            engine.setAutomixInBackground(false)
            engine.setAutomixInBackground(false)
            guard let queued = engine.next?.beatAsks[.intro]?.samples else { return false }
            return queued.side == nil
        }
        #expect(monoUpgrade)
        await playback.state { $0.producing?.musicTask }?.value
        await playback.state { $0.next?.musicTask }?.value
        let upgraded = await playback.state { [$0.producing?.analyses.tail?.analysis, $0.next?.analyses.intro] }
        #expect(reader.reads == 2 && vocals.reads == 2)
        #expect(reader.beats == (beatModel ? 2 : 0))
        for analysis in upgraded {
            #expect(analysis?.cues?.detail == .phrases)
            #expect(analysis?.beats?.source == (beatModel ? .beatThis : .music))
        }
    }

    @Test func lockingDuringAnAppleScanSwitchesBothWindowsToCPU() async throws {
        let gate = MusicGate()
        defer { gate.release() }
        let reader = MusicProbe(gate: gate), vocals = VocalProbe(stereo: false)
        let playback = try await musicBlend(reader, beatModel: true, singing: vocals)
        try #require(reader.reads == 1 && vocals.reads == 0)
        let queued = try #require(await playback.state { $0.next?.beatAsks[.intro]?.samples })
        #expect(queued.side == nil)
        await playback.state { $0.setAutomixInBackground(true) }
        await playback.state { $0.producing?.musicTask }?.value
        await playback.state { $0.next?.musicTask }?.value
        #expect(reader.wasCancelled && reader.reads == 1 && vocals.reads == 2)
        #expect(await playback.state { $0.producing?.analyses.tail?.analysis.cues?.detail == .singing })
        #expect(await playback.state { $0.next?.analyses.intro?.cues?.detail == .singing })
    }

    @Test func droppingAutomixCancelsBothWindowsBeforeThePhoneLocks() async throws {
        let gate = MusicGate()
        defer { gate.release() }
        let reader = MusicProbe(gate: gate), vocals = VocalProbe()
        let playback = try await musicBlend(reader, singing: vocals)
        let task = try #require(await playback.state { $0.producing?.musicTask })
        await playback.state {
            $0.setNext(nil, .gapless, session: 1)
            $0.setAutomixInBackground(true)
        }
        gate.release()
        await task.value
        #expect(task.isCancelled && vocals.reads == 0)
        #expect(await playback.state { !$0.readingMusic && $0.producing?.beatAsks.isEmpty == true })
    }

    @Test func aChangeOfNextSongKeepsTheTailsScanUnderWay() async throws {
        let gate = MusicGate()
        defer { gate.release() }
        let reader = MusicProbe(gate: gate)
        let playback = try await musicBlend(reader)
        let task = try #require(await playback.state { $0.producing?.musicTask })
        let two = try reader.item("two", in: try stretched())
        await playback.state { engine in
            engine.setNext(nil, .automix, session: 1)
            #expect(engine.producing?.beatAsks[.tail] != nil && engine.producing?.musicTask == task)
            engine.setNext(two, .automix, session: 1)
        }
        gate.release()
        await task.value
        #expect(!task.isCancelled && !reader.wasCancelled)
        let tail = await playback.state { $0.producing?.analyses.tail?.analysis }
        #expect(tail?.cues?.detail == .phrases, "heard once, and kept for the new next")
    }

    @Test func stoppingCancelsTheVocalScanAndDropsTheQueuedStereoWindow() async throws {
        let gate = MusicGate()
        defer { gate.release() }
        let reader = MusicProbe(), vocals = VocalProbe(gate: gate)
        let playback = try await musicBlend(reader, background: true, singing: vocals)
        let task = try #require(await playback.state { $0.producing?.musicTask })
        try #require(vocals.reads == 1)
        try #require(await playback.state { $0.next?.beatAsks[.intro]?.samples?.side != nil })
        await playback.state { $0.stop(session: 2) }
        gate.release()
        await task.value
        #expect(task.isCancelled && vocals.reads == 1 && reader.reads == 0)
        #expect(await playback.state { !$0.readingMusic })
    }

    @Test func reusesMeteredWindowsAndUpgradesThemWhenModelsBecomeAvailable() async throws {
        let reader = MusicProbe()
        _ = try await musicBlend(reader, background: true)
        #expect(reader.saves == 2)
        let again = try await musicBlend(reader, background: true)
        #expect(reader.saves == 2 && reader.reads == 0)
        #expect(await again.state { $0.next?.item.analyses?.intro != nil && $0.producing?.item.analyses?.tail != nil })
        _ = try await musicBlend(reader, beatModel: true)
        #expect(reader.beats == 2 && reader.reads == 2 && reader.saves == 4)
    }

    @Test func skipsMeteringOnlyWhenTheCachedGridNeedsNoNewOnsets() async throws {
        let playback = try await musicBlend(MusicProbe(), background: true)
        await playback.state { engine in
            guard let track = engine.next, let intro = track.analyses.intro else {
                Issue.record("Missing cached intro")
                return
            }
            for detail in [MusicCues.Detail.singing, .phrases] {
                track.analyses.intro?.beats = .init(period: 24_000, first: 0, downbeat: 0, source: .beatThis)
                _ = track.intro(frames: Int64(intro.frames), modelling: false, music: detail)
                #expect(track.beatAsks[.intro]?.samples != nil && track.beatAsks[.intro]?.meter == nil)
                track.heardMusic(.intro, reading: nil)
            }
            track.analyses.intro?.beats = nil
            _ = track.intro(frames: Int64(intro.frames), modelling: false, music: .phrases)
            #expect(track.beatAsks[.intro]?.meter?.frames == intro.frames)
            track.heardMusic(.intro, reading: nil)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func upgradesQueuedRhythmWhenFullAnalysisBecomesAvailable(unlocking: Bool) async throws {
        let gate = MusicGate()
        defer { gate.release() }
        let reader = MusicProbe(gate: unlocking ? nil : gate)
        let playback = try await musicBlend(reader, background: true)
        let vocals = VocalProbe(gate: gate)
        reader.detail = unlocking ? .phrases : .instruments
        let tail = await playback.state { engine in
            if unlocking {
                engine.singingReader = vocals
                engine.setBeatTracker(nil, vocalsChanged: true)
            } else {
                engine.setAutomixInBackground(false)
            }
            #expect(engine.next?.beatAsks[.intro]?.samples != nil && engine.next?.beatAsks[.intro]?.meter == nil)
            return engine.producing?.musicTask
        }
        let pending = try #require(tail)
        await gate.waitUntilEntered()
        try #require(reader.reads + vocals.reads == 1)
        reader.detail = .phrases
        if unlocking { await playback.state { $0.setAutomixInBackground(false) } }
        gate.release()
        await pending.value
        await playback.state { $0.producing?.musicTask }?.value
        await playback.state { $0.next?.musicTask }?.value
        let intro = try #require(await playback.state { $0.next?.analyses.intro })
        #expect(intro.cues?.detail == .phrases && intro.beats?.source == .music)
        #expect(reader.reads == 2)
        let replay = try await musicBlend(reader)
        #expect(await replay.state { $0.next?.analyses.intro == intro })
        #expect(reader.reads == 2)
    }

    @Test(.timeLimit(.minutes(1))) func skipsAQueuedUpgradeWhenPowerLimitsReturn() async throws {
        let limited = MusicProbe()
        limited.detail = .instruments
        let playback = try await musicBlend(limited)
        let gate = MusicGate()
        defer { gate.release() }
        let full = MusicProbe(gate: gate)
        let tail = await playback.state { engine in
            engine.setAutomixInBackground(true)
            engine.musicReader = full
            engine.setAutomixInBackground(false)
            return engine.producing?.musicTask
        }
        let pending = try #require(tail)
        await gate.waitUntilEntered()
        try #require(full.reads == 1)
        full.detail = .instruments
        gate.release()
        await pending.value
        await playback.state { $0.next?.musicTask }?.value
        #expect(full.reads == 1)
        #expect(await playback.state { $0.next?.analyses.intro?.cues?.detail == .instruments && $0.next?.beatAsks.isEmpty == true })
    }

    @Test(arguments: [true, false])
    func unlockingDoesNotRepeatAnUnsuccessfulCPUScan(fails: Bool) async throws {
        let vocals = VocalProbe(fails: fails, provisional: true)
        let playback = try await musicBlend(MusicProbe(), background: true, singing: vocals)
        try #require(vocals.reads == 2)
        for _ in 0..<2 {
            await playback.state { engine in
                engine.musicReader = nil
                engine.setAutomixInBackground(true)
                engine.setAutomixInBackground(false)
            }
            await playback.state { $0.producing?.musicTask }?.value
            await playback.state { $0.next?.musicTask }?.value
        }
        #expect(vocals.reads == 2)
        #expect(await playback.state { $0.next?.analyses.intro?.cues?.detail == (fails ? nil : .provisional) })
    }

    @Test func unlockingCanStillRefineAPreviouslyLimitedCPUScan() async throws {
        let limited = VocalProbe(stereo: false, wantsStereo: false)
        let playback = try await musicBlend(MusicProbe(), background: true, singing: limited)
        let full = VocalProbe()
        await playback.state { engine in
            engine.musicReader = nil
            engine.singingReader = full
            engine.setAutomixInBackground(false)
        }
        await playback.state { $0.producing?.musicTask }?.value
        await playback.state { $0.next?.musicTask }?.value
        #expect(limited.reads == 2 && full.reads == 2)
        #expect(await playback.state { $0.next?.analyses.intro?.cues?.detail == .singing })
    }

    @Test(.enabled(if: MusicReading.allowsRefinement))
    func lateWindowsPlanImmediatelyThenUseTheModelReplies() async throws {
        let gate = MusicGate()
        defer { gate.release() }
        let reader = MusicProbe(), vocals = VocalProbe(gate: gate)
        // The stream became complete with about 33 seconds left, inside the full-window deadline.
        let playback = try await musicBlend(reader, beatModel: true, background: true, singing: vocals, from: 24)
        let original = try #require(await playback.state { $0.plan.map { Kept($0.mixer) } })
        #expect(await playback.state { $0.producing?.beatAsks[.tail]?.provisional != nil && $0.next?.beatAsks[.intro]?.provisional != nil })
        gate.release()
        await playback.state { $0.producing?.musicTask }?.value
        await playback.state { $0.next?.musicTask }?.value
        #expect(reader.beats == 2 && vocals.reads == 2 && reader.reads == 0)
        #expect(await playback.state { $0.plan?.mixer !== original.value })
        let windows = await playback.state { [$0.producing?.analyses.tail?.analysis, $0.next?.analyses.intro] }
        #expect(windows.allSatisfy { $0?.beats?.source == .beatThis && $0?.cues?.detail == .singing })
    }

    @Test func skipsPredictionsWhenEvenAShortBlendIsDue() async throws {
        let reader = MusicProbe()
        let playback = try await musicBlend(reader, beatModel: true, from: 44)
        #expect(reader.beats == 0 && reader.reads == 0)
        #expect(await playback.state { $0.producing?.beatAsks.isEmpty == true && $0.next?.beatAsks.isEmpty == true })
    }

    @Test func refusesNewPredictionsUnderCriticalThermalPressure() async throws {
        let reader = MusicProbe(), vocals = VocalProbe()
        for locked in [false, true] {
            let playback = try await musicBlend(reader, beatModel: true, background: locked, singing: vocals, allowModels: false)
            await playback.state { engine in
                engine.setAutomixInBackground(false)
                engine.setBeatTracker(MusicProbe())
                #expect(engine.beatPrepareTask == nil)
                #expect(engine.producing?.beatAsks.isEmpty == true && engine.next?.beatAsks.isEmpty == true)
            }
        }
        #expect(reader.reads == 0 && reader.beats == 0 && vocals.reads == 0 && reader.saves == 2)
    }

    @Test func retriesUncertainSingingOnlyWhenRefinementIsAvailable() async throws {
        let reader = MusicProbe(), firstPass = VocalProbe(stereo: false, wantsStereo: false)
        for _ in 0..<2 { _ = try await musicBlend(reader, background: true, singing: firstPass) }
        #expect(firstPass.reads == 2 && reader.saves == 2)
        let full = VocalProbe()
        for _ in 0..<2 { _ = try await musicBlend(reader, background: true, singing: full) }
        #expect(full.reads == 2 && reader.saves == 4)
    }

    @Test(arguments: [false, true])
    func aFailedUpgradeKeepsTheCachedVoiceWithoutAnotherPrediction(beatModel: Bool) async throws {
        let reader = MusicProbe(), vocals = VocalProbe()
        _ = try await musicBlend(reader, beatModel: beatModel, background: true, singing: vocals)
        reader.fails = true
        let playback = try await musicBlend(reader, beatModel: beatModel, singing: vocals)
        await playback.state { engine in
            engine.setAutomixInBackground(true)
            engine.setAutomixInBackground(false)
            #expect(engine.next?.analyses.intro?.cues?.detail == .singing)
            #expect(engine.next?.beatAsks.isEmpty == true && engine.producing?.beatAsks.isEmpty == true)
        }
        #expect(reader.reads == 2 && vocals.reads == 2 && reader.saves == 2)
    }

    @Test func lockingLeavesSuccessfulForegroundAnalysesAlone() async throws {
        let reader = MusicProbe(), vocals = VocalProbe()
        let playback = try await musicBlend(reader, beatModel: true, singing: vocals)
        let mixer = try #require(await playback.state { $0.plan.map { Kept($0.mixer) } })
        await playback.state { engine in
            engine.setAutomixInBackground(true)
            engine.setAutomixInBackground(false)
        }
        #expect(await playback.state { $0.plan?.mixer === mixer.value })
        _ = try await musicBlend(reader, beatModel: true, background: true, singing: vocals)
        #expect(vocals.reads == 0)
        #expect(reader.reads == 2 && reader.processors.withLock { $0 } == [false, false])
    }

    @Test func keepsTheBeatGridWhenVocalAnalysisFails() async throws {
        let reader = MusicProbe(), vocals = VocalProbe(fails: true)
        let playback = try await musicBlend(reader, beatModel: true, background: true, singing: vocals)
        let locked = await playback.state { [$0.producing?.analyses.tail?.analysis, $0.next?.analyses.intro] }
        for analysis in locked {
            #expect(analysis?.beats?.source == .beatThis)
            #expect(analysis?.cues == nil && analysis?.voice == nil)
        }
        _ = try await musicBlend(reader, beatModel: true, background: true, singing: vocals)
        #expect(reader.reads == 0 && reader.processors.withLock { $0 } == [true, true])
        #expect(vocals.reads == 4)
        _ = try await musicBlend(reader, beatModel: true)
        #expect(reader.reads == 2 && reader.beats == 2)
    }

    @Test func usesMusicCuesAndBeatsWithoutTheDownloadAndKeepsBothWindows() async throws {
        let reader = MusicProbe()
        let playback = try await musicBlend(reader)
        let windows = await playback.state { [$0.producing?.analyses.tail?.analysis, $0.next?.analyses.intro] }
        #expect(reader.reads == 2)
        for window in windows {
            let analysis = try #require(window)
            let cues = try #require(analysis.cues)
            #expect(cues.vocals(rate: 1, frames: 34) == [2..<4, 8..<10])
            #expect(cues.phrase(near: 5, tolerance: 0.1) && cues.drums(at: 13) && !cues.bass(at: 13))
            #expect(analysis.voice == .sung(first: 2 * Fixtures.rate, last: 10 * Fixtures.rate))
            let beats = try #require(analysis.beats)
            #expect(abs(beats.period / Fixtures.rate - 0.625) < 0.001)
        }
        let replay = try await musicBlend(reader)
        let reused = await replay.state { [$0.producing?.analyses.tail?.analysis, $0.next?.analyses.intro] }
        #expect(reused == windows)
        #expect(reader.reads == 2, "replaying the saved pair needs no new prediction")
    }

    @Test(arguments: [true, false])
    func upgradesOnlyMissingModels(beatFirst: Bool) async throws {
        let reader = MusicProbe()
        reader.detail = beatFirst ? .instruments : .phrases
        let first = try await musicBlend(reader, beatModel: beatFirst)
        #expect(reader.reads == 2 && reader.beats == (beatFirst ? 2 : 0))
        #expect(await first.state { $0.next?.analyses.intro?.cues?.detail == reader.detail })
        reader.detail = .phrases
        let upgraded = try await musicBlend(reader, beatModel: true)
        let windows = await upgraded.state { [$0.producing?.analyses.tail?.analysis, $0.next?.analyses.intro] }
        for analysis in windows {
            #expect(analysis?.cues?.detail == .phrases)
            #expect(analysis?.beats?.source == .beatThis)
        }
        #expect(reader.reads == (beatFirst ? 4 : 2))
        #expect(reader.beats == 2)
        _ = try await musicBlend(reader, beatModel: true)
        #expect(reader.reads == (beatFirst ? 4 : 2) && reader.beats == 2)
    }

    @Test func oneGoodBeatGridCanImproveAnExistingPlan() async throws {
        let reader = MusicProbe(firstBeatOnly: true)
        let playback = try await musicBlend(reader)
        let original = try #require(await playback.state { $0.plan.map { Kept($0.mixer) } })
        let tasks = await playback.state { engine in
            engine.setBeatTracker(reader)
            return (engine.producing?.beatTasks ?? []) + (engine.next?.beatTasks ?? [])
        }
        for task in tasks { await task.value }
        #expect(tasks.count == 2 && reader.beats == 2 && reader.reads == 2)
        let grids = await playback.state { [$0.producing?.analyses.tail?.analysis.beats?.source, $0.next?.analyses.intro?.beats?.source] }
        #expect(grids.contains(.beatThis) && grids.contains(.music))
        #expect(await playback.state { $0.plan?.mixer !== original.value })
    }

    @Test func removingTheBeatModelLeavesTheMusicReaderRunning() async throws {
        let gate = MusicGate()
        defer { gate.release() }
        let reader = MusicProbe(gate: gate)
        let playback = try await musicBlend(reader, beatModel: true)
        let tail = try #require(await playback.state { $0.producing?.musicTask })
        await playback.state { $0.setBeatTracker(nil) }
        #expect(!tail.isCancelled)
        gate.release()
        await tail.value
        await playback.state { $0.next?.musicTask }?.value
        #expect(reader.reads == 2)
        #expect(await playback.state { $0.next?.analyses.intro?.cues?.detail == .phrases })
    }

    @Test func dropsTheWaitingIntroWhenTheBlendStartsBeforeTheTailAnswers() async throws {
        let gate = MusicGate()
        defer { gate.release() }
        let reader = MusicProbe(gate: gate)
        let playback = try await musicBlend(reader)
        let tail = try #require(await playback.state { $0.producing?.musicTask })
        try #require(await playback.state { $0.next?.beatAsks[.intro]?.samples != nil }, "intro queued behind the tail")
        #expect(await playback.state { $0.next?.beatAsks[.intro]?.samples?.side == nil })
        for _ in 0..<61 {
            if await playback.state({ $0.fade != nil }) { break }
            _ = await playback.render(seconds: 1)
        }
        let mixer = try #require(await playback.state { $0.fade.map { Kept($0.mixer) } })
        let cleared = await playback.state { $0.producing?.item.id == "two" && $0.producing?.beatAsks[.intro] == nil }
        #expect(cleared, "the promoted track released its unanalysed intro")
        gate.release()
        await tail.value
        #expect(reader.reads == 1)
        #expect(await playback.state { $0.fade?.mixer === mixer.value }, "the late tail left the blend alone")
    }

    @Test func playsThroughWhenMusicAnalysisFails() async throws {
        let reader = MusicProbe(fails: true), vocals = VocalProbe(stereo: false)
        let playback = try await musicBlend(reader, singing: vocals)
        #expect(reader.reads == 2 && vocals.reads == 2)
        await playback.state { engine in
            engine.setAutomixInBackground(true)
            engine.setAutomixInBackground(false)
            #expect(engine.next?.beatAsks.isEmpty == true && engine.producing?.beatAsks.isEmpty == true)
        }
        let detail = await playback.state { [$0.producing?.analyses.tail?.analysis.cues?.detail, $0.next?.analyses.intro?.cues?.detail] }
        #expect(detail == [.singing, .singing], "fallback details: \(detail)")
        let fallback = await playback.state { $0.plan?.decks != nil }
        #expect(fallback, "the two click tracks still meet on the beat")
        for _ in 0..<61 {
            if playback.events.contains(.advanced(id: "two")) { break }
            _ = await playback.render(seconds: 1)
        }
        #expect(playback.events == [.buffering(true), .started(id: "one"), .buffering(false), .advanced(id: "two")])
    }
}
