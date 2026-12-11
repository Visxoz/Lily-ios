/// Where an item's sound ends, and Automix's analyses of its end and start, with the beat model's windows of them
extension Track {
    /// A window the beat model looks at, its meter, frames, voice and tone kept for the answer, where its window starts in
    /// them, the model's input until handed on, and its analysis from the onsets alone once a blend waits no longer
    struct BeatAsk {
        let meter: Automix.Meter
        let frames: Int
        let voice: Automix.Voice?
        let tone: Automix.Tone?
        /// No classifier failed, so the analysis may be saved
        let heard: Bool
        let start: Double
        var mel: [Float]?
        var unseeded: Automix.Analysis?

        func analysis(seed: Automix.Beats? = nil) -> Automix.Analysis {
            meter.analysis(frames: frames, seed: seed, voice: voice, tone: tone)
        }
    }

    /// The meters a window is fed to, sharing one mono downmix buffer across meter, voice, tone and the beat model
    private struct Meters {
        var meter: Automix.Meter
        let sung: SungMeter?
        let tone: ToneMeter?
        private var mono: [Float] = []

        init(rate: Double, frames: Int) {
            meter = Automix.Meter(rate: rate, frames: frames)
            (sung, tone) = (SungMeter(rate: rate), ToneMeter(rate: rate))
        }

        /// Downmixes `count` frames once for the beat model's `mel`, the meters taking the `metered` of them
        mutating func add(_ channels: Crossfade.Channels, count: Int, metered: Range<Int>, mel: BeatMel?) {
            guard count > 0 else { return }
            if mono.count < count { mono = [Float](repeating: 0, count: count) }
            mono.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                Crossfade.mono(channels, count: count, into: base)
                mel?.add(mono: base, count: count)
                guard !metered.isEmpty else { return }
                let (read, taken) = (UnsafePointer(base + metered.lowerBound), metered.count)
                meter.add(mono: read, count: taken)
                sung?.add(mono: read, count: taken)
                tone?.add(mono: read, count: taken)
            }
        }

        /// Read over `frames`, the classifier finished before its failure is looked at
        func ask(frames: Int, start: Double = 0, mel: [Float]? = nil) -> BeatAsk {
            let (voice, tonal) = (sung?.voice(within: frames), tone?.tone())
            // Only keep the analysis when the voice classifier ran without failing
            return BeatAsk(meter: meter, frames: frames, voice: voice, tone: tonal, heard: sung?.failed == false, start: start, mel: mel)
        }
    }

    /// Cuts at most `limit` output frames so a long quiet passage or hidden track is not mistaken for the end, nil
    /// until the file is complete
    func soundEnd(limit: Int64) -> Int64? {
        nativeSoundEnd(limit: nativeFrames(limit)).map(outputFrames)
    }

    /// As `soundEnd` in native frames, handing `measure` the `measured` frames before them too with each run's first
    /// frame, nil until the file is complete
    private func nativeSoundEnd(limit: Int64, measuring measured: Int64 = 0, _ measure: (Crossfade.Channels, Int, Int64) -> Void = { _, _, _ in }) -> Int64? {
        guard let length = nativeLength else { return nil }
        // Each seek or resume plans the fade again, and a complete file's end never moves
        if measured == 0, let end = foundEnd ?? analyses.tail?.end { return end }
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
        guard scanned else { return length }
        if measured == 0 { foundEnd = end }
        return end
    }

    /// As `soundEnd`, with Automix's analysis of `frames` before the cut in native frames, empty for an unreadable end
    /// so it switches without a blend, `modelling` also waits for the beat model's answer on the 30 s before the end
    func tail(limit: Int64, frames: Int64, modelling: Bool) -> (end: Int64, analysis: Automix.Analysis)? {
        if let tail = analyses.tail { return (tail.end, tail.analysis) }
        if let ask = beatAsks[.tail] { return modelling ? nil : foundEnd.map { (end: $0, analysis: unseeded(.tail, ask)) } }
        guard let length = nativeLength, let rate = nativeRate else { return nil }
        let cut = max(length - limit, 0)
        let measured = Self.decoding(frames, rate: rate, modelling: modelling)
        let (from, meterFrom) = (max(cut - measured, 0), max(cut - frames, 0))
        var meters = Meters(rate: rate, frames: Int(limit + frames))
        let mel = modelling ? BeatMel(rate: rate, seconds: Double(length - from) / rate) : nil
        guard let end = nativeSoundEnd(limit: limit, measuring: measured, { channels, count, start in
            // The meters take their own window alone, so the planner's is as it is without the model
            let skip = Int(min(max(meterFrom - start, 0), Int64(count)))
            meters.add(channels, count: count, metered: skip..<count, mel: mel)
        }) else { return nil }
        foundEnd = end
        // The 30 s whose last frame is centred at or before the sound end
        let first = Int(Double(end - from) / rate * BeatMel.framesPerSecond) + 1 - BeatMel.windowFrames
        let start = Double(from - meterFrom) + Double(first) * rate / BeatMel.framesPerSecond
        return analyse(.tail, meters, frames: Int(end - meterFrom), mel: mel, from: first, start: start).map { (end: end, analysis: $0) }
    }

    /// Automix's analysis of its next `frames` in native frames from the lead trimmed, nil until their bytes have
    /// arrived, `modelling` waits for 30 s of them and the beat model's answer as `tail` does
    func intro(frames: Int64, modelling: Bool) -> Automix.Analysis? {
        if let intro = analyses.intro { return intro }
        if let ask = beatAsks[.intro] { return modelling ? nil : unseeded(.intro, ask) }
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
                    loader.demand(upTo: needed)
                    return nil
                }
            } else {
                demandNextRange()
                return nil
            }
        }
        let (wanted, total) = (Int(frames), Int(scanned))
        var meters = Meters(rate: rate, frames: wanted)
        let mel = modelling ? BeatMel(rate: rate, seconds: BeatMel.seconds) : nil
        var fed = 0
        guard scan(from: startFrame, { channels, count, _ in
            let taken = min(count, total - fed)
            meters.add(channels, count: taken, metered: 0..<max(min(taken, wanted - meters.meter.frames), 0), mel: mel)
            fed += taken
            return fed < total
        }) else {
            if !state.complete { demandNextRange() }
            return nil
        }
        return analyse(.intro, meters, frames: meters.meter.frames, mel: mel)
    }

    /// Wakes an upcoming-capped or paced loader to fetch another range for analysis
    private func demandNextRange() {
        let target = loader.available + StreamLoader.rangeLength
        loader.demand(upTo: loader.total > 0 ? min(loader.total, target) : target)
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
        let metered = meters.meter.frames > 0
        if let mel, metered {
            mel.finish()
            beatAsks[window] = meters.ask(frames: frames, start: start, mel: mel.window(from: first))
            return nil
        }
        let ask = meters.ask(frames: frames)
        let analysis = ask.analysis()
        // One that would not decode or classify is not saved, so the next play tries again
        keep(window, analysis, modelled: false, saving: ask.heard && metered)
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

    /// A window's analysis from the beat model's answer, from the onsets alone should it give no grid in the window,
    /// `modelled` false for a failure so the model is asked again next play, true when its grid was kept
    @discardableResult
    func answered(_ window: AutomixAnalyses.Window, seed: Automix.Seed?, modelled: Bool) -> Bool {
        guard let ask = beatAsks.removeValue(forKey: window), let rate = nativeRate else { return false }
        let seeded = seed?.beats(rate: rate, from: ask.start, within: ask.frames).map { ask.analysis(seed: $0) }
        keep(window, seeded ?? ask.unseeded ?? ask.analysis(), modelled: modelled, saving: ask.heard)
        return seeded != nil
    }

    /// The window's analysis from its onsets alone, made once for a blend that waits for the model no longer
    private func unseeded(_ window: AutomixAnalyses.Window, _ ask: BeatAsk) -> Automix.Analysis {
        if let analysis = ask.unseeded { return analysis }
        let analysis = ask.analysis()
        beatAsks[window]?.unseeded = analysis
        return analysis
    }

    /// Drops pending beat requests and any unmodelled cached windows when the beat model changes
    func resetBeats(modelling: Bool) {
        for task in beatTasks { task.cancel() }
        beatTasks.removeAll()
        beatAsks.removeAll()
        if modelling {
            let hadIntro = analyses.intro != nil
            let hadTail = analyses.tail != nil
            analyses = analyses.fresh(modelling: true) ?? AutomixAnalyses()
            if hadIntro && analyses.intro == nil { unsaved.remove(.intro) }
            if hadTail && analyses.tail == nil { unsaved.remove(.tail) }
        }
    }

    /// Kept for the item's later plays, handed on to be saved should `saving`
    private func keep(_ window: AutomixAnalyses.Window, _ analysis: Automix.Analysis, modelled: Bool, saving: Bool) {
        switch window {
        case .intro:
            analyses.intro = analysis
        case .tail:
            analyses.tail = foundEnd.map { AutomixAnalyses.Tail(end: $0, analysis: analysis) }
        }
        analyses.mark(window, modelled: modelled)
        guard saving else {
            unsaved.insert(window)
            return
        }
        unsaved.remove(window)
        // A window kept unsaved stays out of this save too, else the next play would load it and never try again
        var saved = analyses
        if unsaved.contains(.intro) {
            saved.intro = nil
            saved.mark(.intro, modelled: false)
        }
        if unsaved.contains(.tail) {
            saved.tail = nil
            saved.mark(.tail, modelled: false)
        }
        item.analysed?(saved)
    }
}
