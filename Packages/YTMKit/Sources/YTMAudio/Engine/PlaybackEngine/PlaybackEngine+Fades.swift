import Foundation
import os

/// Plans the fade into the next item, and hands Automix's windows to the beat model
extension PlaybackEngine {
    /// Seconds to spare past the tail's analysis before a blend waits no longer for the beat model
    private static let beatWaitSeconds = 3.0
    /// Song seconds Automix's reach adds so a slow phone on mobile data can still resolve, fetch and model both songs
    static let beatModelSeconds = 40.0

    func useAutomixModels(_ files: AudioPlayer.ModelFiles, replacing old: AudioPlayer.ModelFiles) {
        let vocalsChanged = files.events != old.events || files.vocals != old.vocals
        if vocalsChanged {
            singingReader = files.events.map { SingingReader(eventsURL: $0, vocalsURL: files.vocals) }
        }
        // Adding the vocal models leaves a warm beat tracker in place.
        let tracker = files.beats == old.beats ? beatTracker : files.beats.map(BeatTracker.init)
        setBeatTracker(tracker, vocalsChanged: vocalsChanged)
    }

    private func prepareBeatModelIfNeeded() {
        guard beatPreparationPending, !automixInBackground, beatPrepareTask == nil, let tracker = beatTracker, modelWorkAllowed() else { return }
        beatPrepareTask = Task(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            let ready = await tracker.prepare()
            guard !Task.isCancelled else { return }
            await self?.beatModelPrepared(ready)
        }
    }

    private func beatModelPrepared(_ ready: Bool) {
        guard !Task.isCancelled else { return }
        if ready { beatPreparationPending = false }
        beatPrepareTask = nil
    }

    func setBeatTracker(_ tracker: (any BeatTracking)?, vocalsChanged: Bool = false) {
        if beatTracker !== tracker {
            beatPrepareTask?.cancel()
            beatPrepareTask = nil
            beatTracker = tracker
            beatPreparationPending = tracker != nil
            prepareBeatModelIfNeeded()
        }
        if let plan, plan.from.position >= plan.start { return }
        let waitForModels = tracker != nil || musicDetail != nil
        for (track, window) in [(producing, AutomixAnalyses.Window.tail), (next, .intro)] {
            guard let track else { continue }
            track.resetBeats(removing: tracker == nil && !vocalsChanged)
            _ = resumeMusicUpgrade(track, window)
        }
        if next != nil, nextTransition == .automix {
            _ = replan(waitForModels: waitForModels)
            fill()
        }
    }

    /// Refreshes where the two songs are sung and replans an unstarted Automix blend with the new spans
    func updateNextSung(_ sung: Sung, session: UInt64) {
        guard session == self.session, sung != nextSung else { return }
        nextSung = sung
        refreshAutomix()
    }

    func refreshAutomix() {
        if nextTransition == .automix, replan() {
            fill()
        }
    }

    /// Cuts at most `silenceTrimSeconds` of trailing silence so the blend ends where the music does, waiting for a
    /// last blend's deck to drain as its decoder is ahead
    func planFade(waitForModels: Bool = true) {
        guard plan == nil, fade == nil, loop == nil, let next, next.leadTrimmed, let track = producing, track.deck == nil,
              let rate = track.sampleRate, let nextRate = next.nativeRate, next.canMatchRate(rate),
              track.length != nil else { return }
        let limit = Self.trimFrames(rate)
        let (start, length, style, decks): (Int64, Int64, Automix.Style, Automix.Decks?)
        var made: FadePlan.Made?
        switch nextTransition {
        case .gapless:
            return
        case .crossfade(let seconds, let curve):
            guard let found = track.soundEnd(limit: limit) else { return }
            // What is scheduled already plays as it is, so a late plan shortens the fade
            let from = max(found - Int64(seconds * rate), track.position)
            (start, length, style, decks) = (from, max(found - from, 0), .fade(curve), nil)
        case .automix:
            let budget = waitForModels ? modelBudget(track) : .none
            let tracker = budget == .none ? nil : beatTracker
            let outRate = track.nativeRate ?? rate
            let detail = budget == .none ? nil : musicDetail
            let tailModels = budget == .none ? (beats: false, music: false)
                : track.models(for: .tail, tracker: tracker != nil, reader: detail)
            let introModels = budget == .none ? (beats: false, music: false)
                : next.models(for: .intro, tracker: tracker != nil, reader: detail)
            let ending = track.tail(
                limit: Self.trimFrames(outRate), frames: Int64(Automix.tailSeconds * outRate),
                modelling: tracker != nil && tailModels.beats, music: tailModels.music ? detail : nil
            )
            let opening = next.intro(
                frames: Int64(Automix.introSeconds * nextRate), modelling: tracker != nil && introModels.beats,
                music: introModels.music ? detail : nil
            )
            if tailModels.music || introModels.music { readMusic() }
            if let tracker {
                askBeats(track, tracker)
                askBeats(next, tracker)
            }
            guard let opening, let (nativeEnd, nativeTail) = ending else {
                // Reuse the pending meters immediately. Don't retry an intro still waiting on bytes.
                if budget == .opportunistic, opening != nil || next.beatAsks[.intro] != nil {
                    planFade(waitForModels: false)
                }
                return
            }
            let found = track.outputFrames(nativeEnd)
            let tail = outRate == rate ? nativeTail : nativeTail.scaled(by: rate / outRate)
            let intro = nextRate == rate ? opening : opening.scaled(by: rate / nextRate)
            let introStart = Double(next.position) / (next.sampleRate ?? nextRate)
            let voices = Automix.Voices(
                nextSung, tail: tail, intro: intro, tailEnd: Double(found) / rate, introStart: introStart, rate: rate
            )
            // Within what is yet to be scheduled, so the beats still land together
            let outgoing = Self.normalised(track.loudnessGain, by: normalise)
            let incoming = Self.normalised(next.loudnessGain, by: normalise)
            let mix = Automix.plan(
                tail: tail, intro: intro, rate: rate, room: Int(max(found - track.position, 0)), voices: voices,
                gainRatio: outgoing > 0 ? incoming / outgoing : 0
            )
            // The planner counts from the start of the tail.
            (start, length, style, decks) = (found - Int64(tail.frames) + Int64(mix.start), Int64(mix.frames), mix.style, mix.decks)
            // The planner blends two grids on one clock, stretched or as they are, and hands every other pair over
            let synced = if case .blend = style { tail.beats != nil && intro.beats != nil } else { false }
            let blend = AutomixState.Blend(
                start: Double(start) / rate, entry: introStart, frames: mix.frames, rate: rate, synced: synced, decks: decks,
                outgoing: AutomixState.Beat(tail.beats, from: Double(found - Int64(tail.frames)) / rate, frames: tail.frames, rate: rate),
                incoming: AutomixState.Beat(intro.beats, from: introStart, frames: intro.frames, rate: rate)
            )
            made = (style, tail.beats?.source, intro.beats?.source, Double(found - track.position) / rate, blend)
        }
        plan = FadePlan(
            from: track, start: start, length: length, mixer: Automix.Mixer(frames: Int(length), style: style, rate: rate),
            decks: decks, made: made
        )
    }

    enum ModelBudget { case none, opportunistic, wait }

    func modelBudget(_ track: Track) -> ModelBudget {
        guard let length = track.length, let rate = track.sampleRate else { return .none }
        let speed = Double(max(graph.speed, 1))
        let spare = Double(length - Self.trimFrames(rate) - track.position) / (rate * speed)
        guard spare > Automix.maxSeconds / speed + Self.beatWaitSeconds, modelWorkAllowed() else { return .none }
        if spare > Automix.tailSeconds / speed + Self.beatWaitSeconds { return .wait }
        // A late stream can still improve a short blend without holding up the onset plan.
        return MusicReading.allowsRefinement ? .opportunistic : .none
    }

    /// A late answer can improve the current plan even if the other model hasn't finished.
    private func replan(waitForModels: Bool = false) -> Bool {
        guard let old = plan else {
            guard waitForModels else { return false }
            planFade(waitForModels: true)
            return plan != nil
        }
        guard old.from.position < old.start else { return false }
        plan = nil
        planFade(waitForModels: waitForModels)
        guard plan != nil else {
            plan = old
            return false
        }
        return true
    }

    var musicDetail: MusicCues.Detail? {
        if !automixInBackground, let musicReader { return musicReader.detail }
        return singingReader?.detail
    }

    func setAutomixInBackground(_ background: Bool) {
        guard automixInBackground != background else { return }
        backgroundFlag.store(background, ordering: .relaxed)
        if background {
            foregroundScan?.finish()
            foregroundScan = nil
            beatPrepareTask?.cancel()
            beatPrepareTask = nil
            return
        }
        prepareBeatModelIfNeeded()
        guard nextTransition == .automix, let track = producing, let next, track.deck == nil,
              modelBudget(track) != .none, let detail = musicDetail else { return }
        let tail = track.offerMusicUpgrade(.tail, detail: detail)
        let intro = next.offerMusicUpgrade(.intro, detail: detail)
        guard tail || intro else { return }
        _ = replan(waitForModels: true)
        fill()
    }

    /// Close the stream on lock so the CPU needn't wait for Apple's session to wind down.
    private func readWindow(
        _ audio: VocalAudio, for track: Track, window: AutomixAnalyses.Window, rhythm: Bool, cached: MusicCues.Detail?
    ) async -> (reading: MusicReading, lateMeter: Automix.Meter?)? {
        guard !Task.isCancelled, modelWorkAllowed() else { return nil }
        func recordAttempt(_ detail: MusicCues.Detail) {
            guard !Task.isCancelled else { return }
            track.attemptedMusic[window] = max(track.attemptedMusic[window] ?? .provisional, detail)
        }
        if !automixInBackground, let musicReader {
            let detail = musicReader.detail
            // Power limits can drop a queued phrase scan back to the instrument data we already have.
            if let cached, cached >= detail { return nil }
            let (stream, reply) = AsyncStream<MusicReading>.makeStream()
            foregroundScan = reply
            defer {
                // An interrupted session may retry on unlock. A completed attempt waits for richer detail.
                if foregroundScan != nil { recordAttempt(detail) }
                foregroundScan = nil
            }
            let scan = Task.detached(priority: .utility) { [audio] in
                defer { reply.finish() }
                guard !Task.isCancelled,
                      let reading = try? await musicReader.read(audio.detectionMix, rate: audio.rate, rhythm: rhythm) else { return }
                reply.yield(reading)
            }
            reply.onTermination = { _ in scan.cancel() }
            for await reading in stream {
                // Unlock or power recovery can add rhythm to a queued vocal-only scan.
                guard reading.seed != nil, track.beatAsks[window]?.meter == nil, !Task.isCancelled else { return (reading, nil) }
                return (reading, await audio.meter())
            }
        }
        guard !Task.isCancelled, modelWorkAllowed(), let singingReader else { return nil }
        let detail = singingReader.detail
        if let cached, cached >= detail { return nil }
        defer { recordAttempt(detail) }
        guard let reading = try? await singingReader.read(audio) else { return nil }
        return (reading, nil)
    }

    /// One session at a time. A skip can drop the waiting window without ever starting its model.
    private func readMusic() {
        guard !readingMusic, nextTransition == .automix else { return }
        for (track, window) in [(producing, AutomixAnalyses.Window.tail), (next, .intro)] {
            guard let track, !track.isCancelled, let ask = track.beatAsks[window], let samples = ask.samples else { continue }
            let grid = ask.grid ?? ask.cached?.beats
            let rhythm = Automix.needsRhythm(grid)
            let cached = ask.cached?.cues?.detail
            track.beatAsks[window]?.samples = nil
            readingMusic = true
            track.musicTask = Task(priority: .utility) { [self] in
                let result = await readWindow(samples, for: track, window: window, rhythm: rhythm, cached: cached)
                readingMusic = false
                if !Task.isCancelled {
                    track.heardMusic(window, reading: result?.reading, lateMeter: result?.lateMeter)
                    refresh(track, window, changed: result != nil)
                }
                readMusic()
            }
            return
        }
    }

    private func askBeats(_ track: Track, _ tracker: any BeatTracking) {
        for (window, mel) in track.takeMels() {
            track.beatTasks.append(Task(priority: .utility) { [self] in
                let answer: (seed: Automix.Seed?, modelled: Bool)
                do {
                    guard modelWorkAllowed() else { throw CancellationError() }
                    answer = (try await tracker.seed(mel, cpuOnly: { self.automixInBackground }), true)
                } catch {
                    answer = (nil, false)
                }
                // A prediction under way still answers after its track is gone or `resetBeats` asked afresh
                guard !Task.isCancelled else { return }
                let seeded = track.answered(window, seed: answer.seed, modelled: answer.modelled)
                refresh(track, window, changed: seeded)
            })
        }
    }

    private func resumeMusicUpgrade(_ track: Track, _ window: AutomixAnalyses.Window) -> Bool {
        guard track.deferredMusic == window, !automixInBackground, let detail = musicDetail else { return false }
        return track.offerMusicUpgrade(window, detail: detail)
    }

    /// Late answers still count for the next play. Leave a blend that's already started alone.
    private func refresh(_ track: Track, _ window: AutomixAnalyses.Window, changed: Bool) {
        guard track === producing || track === next else { return }
        let retry = resumeMusicUpgrade(track, window)
        if changed || retry, nextTransition == .automix, window == (track === producing ? .tail : .intro) {
            _ = replan(waitForModels: retry)
        }
        fill()
        reportAutomix()
    }

    /// Emits what Automix is doing if it changed, run after whatever could have changed it
    func reportAutomix() {
        guard reportsAutomix else { return }
        let state = automixState
        guard reportedAutomix?.session != session || reportedAutomix?.state != state else { return }
        reportedAutomix = (session, state)
        emit(.automix(state))
    }

    /// By what is heard, as the schedule runs seconds ahead of it, nil with nothing playing
    var automixState: AutomixState? {
        guard let heard else { return nil }
        if let blend = heard.mixedIn {
            return AutomixState(id: heard.item.id, bpm: blend.incoming?.bpm ?? heard.bpm(.intro), nextBPM: next?.bpm(.intro), stage: .blending(blend))
        }
        let switched = producing === heard ? nil : producing
        let following = switched ?? next
        let planned = switched?.mixedIn ?? plan.flatMap { $0.length > 0 ? $0.made?.blend : nil }
        let stage: AutomixState.Stage = if let planned {
            .planned(planned)
        } else if let following, switched != nil || plan != nil || nextTransition != .automix || !canBlend(heard, into: following) {
            .unmixed
        } else {
            .waiting
        }
        return AutomixState(
            id: heard.item.id, bpm: planned?.outgoing?.bpm ?? heard.bpm(.tail),
            nextBPM: planned?.incoming?.bpm ?? following?.bpm(.intro), stage: stage
        )
    }

    /// False only once both rates are known and the two can't share a player
    private func canBlend(_ track: Track, into next: Track) -> Bool {
        guard let rate = track.sampleRate, next.nativeRate != nil else { return true }
        return next.canMatchRate(rate)
    }
}

extension Logger {
    /// One line per Automix transition, never a song's ID or title
    static let automix = Logger(subsystem: "Lily", category: "Automix")
}
