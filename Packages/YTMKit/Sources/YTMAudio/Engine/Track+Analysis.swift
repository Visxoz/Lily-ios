/// Where an item's sound ends, and Automix's analyses of its end and start, with the beat model's windows of them
extension Track {
    /// Both models can answer for the same scan. Keep what arrives before the blend has to start.
    struct BeatAsk {
        var meter: Automix.Meter?
        let frames: Int
        var voice: Automix.Voice?
        let tone: Automix.Tone?
        let start: Double
        var mel: [Float]?
        var samples: VocalAudio?
        var cues: MusicCues?
        var grid: Automix.Beats?
        var waitingForMusic = false
        var waitingForBeat = false
        var modelled = false
        var cached: Automix.Analysis?
        var provisional: Automix.Analysis?

        func analysis() -> Automix.Analysis {
            if var result = cached {
                result.update(beats: grid, voice: voice, cues: cues)
                return result
            }
            guard let meter else { return .empty }
            var result = meter.analysis(frames: frames, seed: grid, voice: voice, tone: tone)
            result.cues = cues
            return result
        }
    }

    /// The meters a window is fed to, sharing one mono downmix buffer across meter, voice, tone and the beat model
    private struct Meters {
        private var meter: Automix.Meter?
        private(set) var frames = 0
        let tone: ToneMeter?
        private let samples: MusicSamples?
        private let needsAudible: Bool
        private var mono: [Float] = []

        init(rate: Double, frames: Int, modelling: Bool, music: MusicCues.Detail?, stereo: Bool, cached: Automix.Analysis?) {
            if cached == nil || modelling || (music == .phrases && Automix.needsRhythm(cached?.beats)) {
                meter = Automix.Meter(rate: rate, frames: frames)
            }
            tone = cached == nil ? ToneMeter(rate: rate) : nil
            let stereoSamples = stereo && music == .singing
            samples = music == nil ? nil : MusicSamples(rate: rate, frames: frames, stereo: stereoSamples)
            needsAudible = meter != nil || tone != nil || (samples != nil && !stereoSamples)
        }

        /// Downmixes `count` frames once for the beat model's `mel`, the meters taking the `metered` of them
        mutating func add(_ channels: Crossfade.Channels, count: Int, metered: Range<Int>, mel: BeatMel?) {
            guard count > 0, mel != nil || !metered.isEmpty else { return }
            let offset = mel == nil ? metered.lowerBound : 0
            let mixCount = mel == nil ? metered.count : count
            if mono.count < mixCount { mono = [Float](repeating: 0, count: mixCount) }
            mono.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                Crossfade.mono((channels.left + offset, channels.right + offset), count: mixCount, into: base)
                var audible: UnsafePointer<Float>?
                if let mel {
                    let mix = VocalAudio.audibleMix(base, left: channels.left, count: count)
                    mel.add(mono: mix, count: count)
                    audible = mix
                }
                guard !metered.isEmpty else { return }
                let (mix, taken) = (base + (metered.lowerBound - offset), metered.count)
                frames += taken
                let left = channels.left + metered.lowerBound
                let heard: UnsafePointer<Float> = needsAudible
                    ? ((taken == count ? audible : nil) ?? VocalAudio.audibleMix(mix, left: left, count: taken))
                    : UnsafePointer(mix)
                meter?.add(mono: heard, count: taken)
                tone?.add(mono: heard, count: taken)
                samples?.add(mix, count: taken, audible: heard)
                samples?.addSide(left: left, replacingMono: mix, count: taken)
            }
        }

        func ask(frames: Int, start: Double, mel: [Float]?) -> BeatAsk {
            let samples = samples?.finish(frames: frames)
            return BeatAsk(
                meter: meter, frames: frames, tone: tone?.tone(), start: start, mel: mel,
                samples: samples, waitingForMusic: samples != nil, waitingForBeat: mel != nil
            )
        }
    }

    /// A steady beat's length in native frames, by `window` before the other, nil off any real tempo
    func beatPeriod(_ window: AutomixAnalyses.Window) -> Double? {
        guard let rate = nativeRate,
              let period = (analyses[window]?.beats ?? analyses[window == .tail ? .intro : .tail]?.beats)?.period,
              Automix.sanePeriod(rate: rate).contains(period) else { return nil }
        return period
    }

    func bpm(_ window: AutomixAnalyses.Window) -> Double? {
        guard let rate = nativeRate, let period = beatPeriod(window) else { return nil }
        return 60 * rate / period
    }

    /// Ask once per window and only for the parts missing from the cache.
    func models(for window: AutomixAnalyses.Window, tracker: Bool, reader: MusicCues.Detail?) -> (beats: Bool, music: Bool) {
        if let ask = beatAsks[window] { return (ask.waitingForBeat, ask.waitingForMusic) }
        guard !scanned.contains(window) else { return (false, false) }
        if window == .tail, analyses.tail != nil, let rate = nativeRate, let length = nativeLength {
            discardStaleTail(length: length, limit: PlaybackEngine.trimFrames(rate))
        }
        let beats = tracker && !analyses.predicted(window)
        guard let reader, nativeRate != nil else { return (beats, false) }
        guard let detail = analyses[window]?.cues?.detail else { return (beats, true) }
        return (beats, detail < reader)
    }

    /// A reduced scan may be enough while locked. Keep it until we can improve it.
    func offerMusicUpgrade(_ window: AutomixAnalyses.Window, detail: MusicCues.Detail) -> Bool {
        if beatAsks[window] != nil {
            deferredMusic = window
            return false
        }
        deferredMusic = nil
        guard !isCancelled, let analysis = analyses[window] else { return false }
        if let kept = analysis.cues?.detail, kept >= detail { return false }
        if let tried = attemptedMusic[window], tried >= detail { return false }
        scanned.remove(window)
        return true
    }

    /// Cuts at most `limit` output frames so a long quiet passage or hidden track is not mistaken for the end, nil
    /// until the file is complete
    func soundEnd(limit: Int64) -> Int64? {
        nativeSoundEnd(limit: nativeFrames(limit)).map(outputFrames)
    }

    // A replacement encode can have the same byte count but a different duration.
    private func discardStaleTail(length: Int64, limit: Int64) {
        guard foundEnd == nil, let tail = analyses.tail, tail.end < length - limit || tail.end > length else { return }
        analyses.discard(.tail)
    }

    /// As `soundEnd` in native frames, handing `measure` the `measured` frames before them too with each run's first
    /// frame, nil until the file is complete
    private func nativeSoundEnd(limit: Int64, measuring measured: Int64 = 0, _ measure: (Crossfade.Channels, Int, Int64) -> Void = { _, _, _ in }) -> Int64? {
        guard let length = nativeLength else { return nil }
        // Each seek or resume plans the fade again, and a complete file's end never moves
        if measured == 0 {
            discardStaleTail(length: length, limit: limit)
            if let end = foundEnd ?? analyses.tail?.end { return end }
        }
        let cut = max(length - limit, 0)
        var end = cut
        let scanned = scan(from: max(cut - measured, 0)) { channels, count, start in
            measure(channels, count, start)
            // Skip silence scanning on the 30 s before `cut`, where `end` cannot advance
            if start + Int64(count) > end {
                let found = Crossfade.soundEnd(channels, count: count)
                if found > 0 {
                    end = max(end, start + Int64(found))
                }
            }
            return true
        }
        guard scanned == .complete else { return measured == 0 ? length : nil }
        if measured == 0 { foundEnd = end }
        return end
    }

    /// As `soundEnd`, with Automix's analysis of `frames` before the cut in native frames, empty for an unreadable end
    /// so it switches without a blend, `modelling` also waits for the beat model's answer on the 30 s before the end
    func tail(
        limit: Int64, frames: Int64, modelling: Bool, music: MusicCues.Detail?
    ) -> (end: Int64, analysis: Automix.Analysis)? {
        if let ask = beatAsks[.tail] { return modelling || music != nil ? nil : foundEnd.map { (end: $0, analysis: provisional(.tail, ask)) } }
        guard let length = nativeLength, let rate = nativeRate else { return nil }
        discardStaleTail(length: length, limit: limit)
        if let tail = analyses.tail, !modelling && music == nil { return (tail.end, tail.analysis) }
        let cut = max(length - limit, 0)
        let measured = Self.decoding(frames, rate: rate, modelling: modelling)
        let (from, meterFrom) = (max(cut - measured, 0), max(cut - frames, 0))
        var meters = Meters(
            rate: rate, frames: Int(limit + frames), modelling: modelling, music: music, stereo: decoder?.channelCount == 2,
            cached: analyses.tail?.analysis
        )
        let mel = modelling ? BeatMel(rate: rate, seconds: Double(length - from) / rate) : nil
        guard let end = nativeSoundEnd(limit: limit, measuring: measured, { channels, count, start in
            // The meters take their own window alone, so the planner's is as it is without the model
            let skip = Int(min(max(meterFrom - start, 0), Int64(count)))
            meters.add(channels, count: count, metered: skip..<count, mel: mel)
        }), end - meterFrom <= Int64(meters.frames) else {
            let fallback = analyses.tail?.end ?? length
            foundEnd = fallback
            return (fallback, failedScan(.tail))
        }
        foundEnd = end
        if end > meterFrom, let cached = analyses.tail, cached.end != end || cached.analysis.frames != Int(end - meterFrom) {
            // An upgrade skipped meters on the strength of a cache hit, so rebuild once for the actual window.
            analyses.discard(.tail)
            return tail(limit: limit, frames: frames, modelling: modelling, music: music)
        }
        // The 30 s whose last frame is centred at or before the sound end
        let first = Int(Double(end - from) / rate * BeatMel.framesPerSecond) + 1 - BeatMel.windowFrames
        let start = Double(from - meterFrom) + Double(first) * rate / BeatMel.framesPerSecond
        if modelling || music != nil { scanned.insert(.tail) }
        return analyse(.tail, meters, frames: Int(end - meterFrom), mel: mel, from: first, start: start).map { (end: end, analysis: $0) }
    }

    /// Automix's analysis of its next `frames` in native frames from the lead trimmed, nil until their bytes have
    /// arrived, `modelling` waits for 30 s of them and the beat model's answer as `tail` does
    func intro(frames: Int64, modelling: Bool, music: MusicCues.Detail?) -> Automix.Analysis? {
        if let ask = beatAsks[.intro] { return modelling || music != nil ? nil : provisional(.intro, ask) }
        if let intro = analyses.intro, !modelling && music == nil { return intro }
        guard leadTrimmed, let rate = nativeRate, let decoder, let source, let format = source.format else { return nil }
        let startFrame = decoder.position
        let scanned = Self.decoding(frames, rate: rate, modelling: modelling)
        // Each try decodes all that has arrived, so it waits until the decoder can reach the last packet, its bytes
        // on disk and another listed after it, as the last listed waits for its padding
        if !state.complete {
            let packets = source.packets
            if let (last, _) = packets.packet(holding: startFrame + scanned + format.leadingFrames), last + 1 < packets.count {
                let needed = Int64(packets[last].offset) + Int64(packets[last].size)
                if needed > loader.available {
                    loader.pace.demand(upTo: needed)
                    return nil
                }
            } else {
                demandNextRange()
                return nil
            }
        }
        let (wanted, total) = (Int(frames), Int(scanned))
        var meters = Meters(
            rate: rate, frames: wanted, modelling: modelling, music: music, stereo: decoder.channelCount == 2,
            cached: analyses.intro
        )
        let mel = modelling ? BeatMel(rate: rate, seconds: BeatMel.seconds) : nil
        var fed = 0
        let result = scan(from: startFrame) { channels, count, _ in
            let taken = min(count, total - fed)
            meters.add(channels, count: taken, metered: 0..<max(min(taken, wanted - meters.frames), 0), mel: mel)
            fed += taken
            return fed < total
        }
        if result == .waiting && !state.complete {
            demandNextRange()
            return nil
        }
        guard result == .complete else { return failedScan(.intro) }
        if meters.frames > 0, let cached = analyses.intro, cached.frames != meters.frames {
            // Rebuild once when a cached intro's frame count no longer matches what we just scanned.
            analyses.discard(.intro)
            return intro(frames: frames, modelling: modelling, music: music)
        }
        if modelling || music != nil { self.scanned.insert(.intro) }
        return analyse(.intro, meters, frames: meters.frames, mel: mel)
    }

    private func failedScan(_ window: AutomixAnalyses.Window) -> Automix.Analysis {
        scanned.insert(window)
        if let cached = analyses[window] { return cached }
        keep(window, .empty, modelled: false)
        return .empty
    }

    /// Wakes an upcoming-capped or paced loader to fetch another range for analysis
    private func demandNextRange() {
        let target = loader.available + StreamLoader.rangeLength
        loader.pace.demand(upTo: loader.total > 0 ? min(loader.total, target) : target)
    }

    /// The frames decoded for a window of `frames`, the model's 30 s at least while `modelling`
    private static func decoding(_ frames: Int64, rate: Double, modelling: Bool) -> Int64 {
        modelling ? max(frames, Int64(BeatMel.seconds * rate)) : frames
    }

    /// Hands the model `mel`'s window from its frame `first`, `start` frames into the meters', nil until it answers,
    /// else keeps the analysis from the onsets alone
    private func analyse(
        _ window: AutomixAnalyses.Window, _ meters: Meters, frames: Int, mel: BeatMel?, from first: Int = 0, start: Double = 0
    ) -> Automix.Analysis? {
        guard frames > 0 else { return failedScan(window) }
        var ask = meters.ask(frames: frames, start: start, mel: mel?.takeWindow(from: first))
        if let cached = analyses[window], cached.frames == frames {
            if !ask.waitingForBeat && !Automix.needsRhythm(cached.beats) {
                ask.meter = nil
            }
            ask.cached = cached
            ask.modelled = analyses.predicted(window)
        } else if ask.meter == nil {
            return failedScan(window)
        }
        if ask.waitingForBeat || ask.waitingForMusic {
            beatAsks[window] = ask
            return nil
        }
        let analysis = ask.analysis()
        keep(window, analysis, modelled: ask.modelled)
        return analysis
    }

    /// The beat model's inputs not yet handed to it, each handed once
    func takeMels() -> [(window: AutomixAnalyses.Window, mel: [Float])] {
        var mels: [(window: AutomixAnalyses.Window, mel: [Float])] = []
        for (window, ask) in beatAsks {
            guard let mel = ask.mel else { continue }
            mels.append((window, mel))
            beatAsks[window]?.mel = nil
        }
        return mels
    }

    /// A failed prediction is worth retrying next play. A good one can still find no steady beat.
    @discardableResult
    func answered(_ window: AutomixAnalyses.Window, seed: Automix.Seed?, modelled: Bool) -> Bool {
        guard var ask = beatAsks[window], let rate = nativeRate else { return false }
        let grid = seed?.beats(rate: rate, from: ask.start, within: ask.frames)
        if var found = grid {
            found.source = .beatThis
            // Phase onto onsets before comparing with Apple Rhythm so Beat This!'s ~25 ms lag doesn't drop bars.
            if let meter = ask.meter { found = meter.beats(frames: ask.frames, seed: found) ?? found }
            ask.grid = found.combining(ask.grid, frames: ask.frames)
        }
        ask.waitingForBeat = false
        ask.modelled = modelled
        finish(window, ask)
        return grid != nil
    }

    func heardMusic(_ window: AutomixAnalyses.Window, reading: MusicReading?, lateMeter: Automix.Meter? = nil) {
        guard var ask = beatAsks[window], let rate = nativeRate else { return }
        if let reading {
            let beatThis = ask.grid ?? (ask.cached?.beats?.source == .beatThis ? ask.cached?.beats : nil)
            if beatThis?.downbeat == nil, var grid = reading.seed?.beats(rate: rate, from: 0, within: ask.frames),
               beatThis == nil || grid.downbeat != nil {
                if let lateMeter {
                    grid = lateMeter.beats(frames: lateMeter.frames, seed: grid, seedRate: rate) ?? grid
                } else if let meter = ask.meter {
                    grid = meter.beats(frames: ask.frames, seed: grid) ?? grid
                }
                grid.source = .music
                ask.grid = grid.combining(ask.grid, frames: ask.frames)
            }
            ask.cues = reading.cues
            ask.voice = reading.cues.voice(rate: rate, frames: ask.frames)
        }
        ask.waitingForMusic = false
        finish(window, ask)
    }

    private func finish(_ window: AutomixAnalyses.Window, _ answer: BeatAsk) {
        var answer = answer
        // Late answers only refine beats, voice and cues; loudness, fade and tone never change.
        answer.provisional?.update(beats: answer.grid, voice: answer.voice, cues: answer.cues)
        if answer.waitingForBeat || answer.waitingForMusic {
            beatAsks[window] = answer
        } else {
            beatAsks[window] = nil
            keep(window, answer.provisional ?? answer.analysis(), modelled: answer.modelled)
        }
    }

    /// Reuse the best answer so far when playback can't wait any longer.
    private func provisional(_ window: AutomixAnalyses.Window, _ ask: BeatAsk) -> Automix.Analysis {
        if let analysis = ask.provisional { return analysis }
        let analysis = ask.analysis()
        beatAsks[window]?.provisional = analysis
        return analysis
    }

    /// Removing Beat This! leaves any independent music scan running.
    func resetBeats(removing: Bool = false) {
        for task in beatTasks { task.cancel() }
        beatTasks.removeAll()
        if removing {
            for (window, ask) in beatAsks where ask.waitingForBeat {
                beatAsks[window]?.mel = nil
                answered(window, seed: nil, modelled: false)
            }
            return
        }
        musicTask?.cancel()
        musicTask = nil
        // A skip can arrive between the two replies. Save whichever model finished.
        for (window, ask) in beatAsks where ask.cues != nil || (ask.modelled && !analyses.predicted(window)) {
            keep(window, ask.provisional ?? ask.analysis(), modelled: ask.modelled)
        }
        beatAsks.removeAll()
        scanned.removeAll()
        deferredMusic = nil
    }

    /// Missing model evidence can be upgraded later without repeating the base analysis.
    private func keep(_ window: AutomixAnalyses.Window, _ analysis: Automix.Analysis, modelled: Bool) {
        guard analyses[window] != analysis || analyses.predicted(window) != modelled
            || (window == .tail && analyses.tail?.end != foundEnd) else { return }
        switch window {
        case .intro:
            analyses.intro = analysis
        case .tail:
            analyses.tail = foundEnd.map { AutomixAnalyses.Tail(end: $0, analysis: analysis) }
        }
        analyses.mark(window, modelled: modelled)
        guard analysis.frames > 0, let save = item.analysed else { return }
        // Empty windows stop retries for this play only.
        var saved = analyses
        if saved.intro?.frames == 0 { saved.intro = nil }
        if saved.tail?.analysis.frames == 0 { saved.tail = nil }
        save(saved)
    }
}
