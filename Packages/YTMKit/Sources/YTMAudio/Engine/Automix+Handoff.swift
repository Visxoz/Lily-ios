extension Automix {
    /// A plain fade keeps the low end if there's no bass to take over at the chosen bar.
    static func bassTrade(
        _ trade: (at: Int, length: Int), tail: Analysis, intro: Analysis, start: Int, frames: Int, rate: Double, decks: Decks?
    ) -> (at: Int, length: Int)? {
        guard tail.bass, intro.bass else { return nil }
        let time = Double(trade.at + trade.length)
        let before = Double(trade.at)
        let after = min(Double(frames), time + Double(trade.length))
        func carriesBass(_ window: Analysis, at frame: Double) -> Bool {
            if let cues = window.cues, cues.detail > .singing, !cues.bass(at: frame / rate) { return false }
            // A global bass measurement can't carry the other deck's lows through a local fade.
            return (window.relativeDB(at: frame) ?? 0) > -20
        }
        guard carriesBass(tail, at: Double(start) + (decks?.outgoing.songFrames(before) ?? before)),
              carriesBass(intro, at: decks?.incoming.songFrames(after) ?? after) else { return nil }
        return trade
    }

    /// Move the bass trade by up to two bars if there's a clearer handover nearby.
    static func handoff(
        preferred: Int, bars: Int, multiple: Int, ramp: ClosedRange<Int>?, outgoing: MusicCues?, incoming: MusicCues?,
        landing: Double, pickup: Double, outPeriod: Double, inPeriod: Double, fadeStart: Double = .infinity
    ) -> Int {
        guard bars > 2, multiple > 0, (outgoing?.detail ?? .singing) > .singing || (incoming?.detail ?? .singing) > .singing else { return preferred }

        // Listen half a beat either side. We want bass just before the trade on the way out, just after on the way in.
        func score(_ cues: MusicCues?, at time: Double, towards beat: Double) -> Int? {
            guard let cues, cues.detail > .singing else { return 0 }
            let (wanted, other) = (time + beat / 2, time - beat / 2)
            let opposite = cues.bass(at: other)
            guard cues.bass(at: wanted) else { return nil }
            var points = opposite ? 6 : 10
            if cues.drums(at: wanted) != cues.drums(at: other) { points += 2 }
            if cues.phrase(near: time, tolerance: abs(beat) / 2) { points += 2 }
            return points
        }

        // The two sets of cues still run at their songs' own tempi through a ramp.
        func fit(_ bar: Int) -> Int? {
            let beats = Double(bar) * barBeats
            guard let out = score(outgoing, at: landing + beats * outPeriod, towards: -outPeriod),
                  let into = score(incoming, at: pickup + beats * inPeriod, towards: inPeriod) else { return nil }
            // Bass marked during an instrumental fade may already be too quiet to carry the mix.
            let fading = landing + (beats - 0.5) * outPeriod >= fadeStart
            return out + into - (fading ? 2 : 0)
        }

        // A lone drum change or phrase marker isn't enough to move the trade.
        var (chosen, best) = (preferred, (fit(preferred) ?? -1) + 1)
        for bar in 1..<bars where bar != preferred && bar.isMultiple(of: multiple) && ramp?.contains(bar) != false {
            let distance = abs(bar - preferred)
            guard distance <= 2, let quality = fit(bar) else { continue }
            let points = quality - distance
            if points > best { (chosen, best) = (bar, points) }
        }
        return chosen
    }
}
