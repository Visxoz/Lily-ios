/// Where an item's sound ends, and Automix's analyses of its end and start, with the beat model's windows of them
extension Track {
    /// A window the beat model looks at, its meter and frames kept for the answer, where its window starts in them, the
    /// model's input until handed on, and its analysis from the onsets alone once a blend waits no longer
    struct BeatAsk {
        let meter: Automix.Meter
        let frames: Int
        let start: Double
        var mel: [Float]?
        var unseeded: Automix.Analysis?
    }

    /// Cuts at most `limit` frames so a long quiet passage or hidden track is not mistaken for the end, handing
    /// `measure` the `measured` frames before them too with each run's first frame, nil until the file is complete
    func soundEnd(limit: Int64, measuring measured: Int64 = 0, _ measure: (Crossfade.Channels, Int, Int64) -> Void = { _, _, _ in }) -> Int64? {
        guard let length else { return nil }
        // Each seek or resume plans the fade again, and a complete file's end never moves
        if measured == 0, let end = foundEnd ?? analyses.tail?.end { return end }
        let cut = max(length - limit, 0)
        var end = cut
        let scanned = scan(from: max(cut - measured, 0)) { channels, count, start in
            measure(channels, count, start)
            let found = Crossfade.soundEnd(channels, count: count)
            if found > 0 {
                end = max(end, start + Int64(found))
            }
            return true
        }
        guard scanned else { return length }
        if measured == 0 { foundEnd = end }
        return end
    }

    /// As `soundEnd`, with Automix's analysis of `frames` before the cut, empty for an unreadable end so it switches
    /// without a blend, `modelling` also waits for the beat model's answer on the 30 s before the sound end
    func tail(limit: Int64, frames: Int64, modelling: Bool) -> (end: Int64, analysis: Automix.Analysis)? {
        if let tail = analyses.tail { return (tail.end, tail.analysis) }
        if let ask = beatAsks[.tail] { return modelling ? nil : foundEnd.map { (end: $0, analysis: unseeded(.tail, ask)) } }
        guard let length, let rate = sampleRate else { return nil }
        let cut = max(length - limit, 0)
        let measured = modelling ? max(frames, Int64(BeatMel.seconds * rate)) : frames
        let (from, meterFrom) = (max(cut - measured, 0), max(cut - frames, 0))
        var meter = Automix.Meter(rate: rate, frames: Int(limit + frames))
        let mel = modelling ? BeatMel(rate: rate, seconds: Double(length - from) / rate) : nil
        guard let end = soundEnd(limit: limit, measuring: measured, { channels, count, start in
            mel?.add(channels, count: count)
            // The meter takes its own window alone, so the planner's is as it is without the model
            let skip = Int(min(max(meterFrom - start, 0), Int64(count)))
            meter.add((channels.left + skip, channels.right + skip), count: count - skip)
        }) else { return nil }
        foundEnd = end
        let analysed = Int(end - meterFrom)
        if let mel, meter.frames > 0 {
            mel.finish()
            // The 30 s whose last frame is centred at or before the sound end
            let first = Int(Double(end - from) / rate * BeatMel.framesPerSecond) + 1 - BeatMel.windowFrames
            let start = Double(from - meterFrom) + Double(first) * rate / BeatMel.framesPerSecond
            beatAsks[.tail] = BeatAsk(meter: meter, frames: analysed, start: start, mel: mel.window(from: first))
            return nil
        }
        let analysis = meter.analysis(frames: analysed)
        // One that wouldn't decode isn't kept, so the next play tries again
        keep(.tail, analysis, modelled: false, saving: meter.frames > 0)
        return (end, analysis)
    }

    /// Automix's analysis of its next `frames` from the lead trimmed, nil until their bytes have arrived, `modelling`
    /// waits for 30 s of them and the beat model's answer as `tail` does
    func intro(frames: Int64, modelling: Bool) -> Automix.Analysis? {
        if let intro = analyses.intro { return intro }
        if let ask = beatAsks[.intro] { return modelling ? nil : unseeded(.intro, ask) }
        guard leadTrimmed, let rate = sampleRate, let source, let format = source.format else { return nil }
        let scanned = modelling ? max(frames, Int64(BeatMel.seconds * rate)) : frames
        // Each try decodes all that has arrived, so it waits until the decoder can reach the last packet: its bytes
        // on disk, and another listed after it, as the last listed waits for its padding.
        if !state.complete {
            let packets = source.packets
            guard let (last, _) = packets.packet(holding: position + scanned + format.leadingFrames), last + 1 < packets.count,
                  Int64(packets[last].offset) + Int64(packets[last].size) <= loader.available else { return nil }
        }
        let (wanted, total) = (Int(frames), Int(scanned))
        var meter = Automix.Meter(rate: rate, frames: wanted)
        let mel = modelling ? BeatMel(rate: rate, seconds: BeatMel.seconds) : nil
        var fed = 0
        guard scan(from: position, { channels, count, _ in
            let taken = min(count, total - fed)
            meter.add(channels, count: min(taken, wanted - meter.frames))
            mel?.add(channels, count: taken)
            fed += taken
            return fed < total
        }) else { return nil }
        if let mel, meter.frames > 0 {
            mel.finish()
            beatAsks[.intro] = BeatAsk(meter: meter, frames: meter.frames, start: 0, mel: mel.window(from: 0))
            return nil
        }
        let analysis = meter.analysis(frames: meter.frames)
        keep(.intro, analysis, modelled: false)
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

    /// A window's analysis from the beat model's answer, `seed` nil should it find no steady beat, `modelled` false
    /// for a failure so the model is asked again next play
    func answered(_ window: AutomixAnalyses.Window, seed: Automix.Seed?, modelled: Bool) {
        guard let ask = beatAsks.removeValue(forKey: window), let rate = sampleRate else { return }
        let made = seed == nil ? ask.unseeded : nil
        keep(window, made ?? ask.meter.analysis(frames: ask.frames, seed: seed?.beats(rate: rate, from: ask.start, within: ask.frames)), modelled: modelled)
    }

    /// The window's analysis from its onsets alone, made once for a blend that waits for the model no longer
    private func unseeded(_ window: AutomixAnalyses.Window, _ ask: BeatAsk) -> Automix.Analysis {
        if let analysis = ask.unseeded { return analysis }
        let analysis = ask.meter.analysis(frames: ask.frames)
        beatAsks[window]?.unseeded = analysis
        return analysis
    }

    /// Kept for the item's later plays, handed on to be saved should `saving`
    private func keep(_ window: AutomixAnalyses.Window, _ analysis: Automix.Analysis, modelled: Bool, saving: Bool = true) {
        switch window {
        case .intro:
            analyses.intro = analysis
        case .tail:
            analyses.tail = foundEnd.map { AutomixAnalyses.Tail(end: $0, analysis: analysis) }
        }
        analyses.mark(window, modelled: modelled)
        if saving { item.analysed?(analyses) }
    }
}
