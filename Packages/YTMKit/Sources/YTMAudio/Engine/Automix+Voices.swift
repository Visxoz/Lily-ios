extension Automix {
    /// The first and last sung frames, relative to the start of the scan.
    enum Voice: Codable, Equatable, Sendable {
        case unsung
        case sung(first: Double, last: Double)
    }

    /// Gap after the last word and before the first, in frames.
    struct Voices {
        var last: Double?
        var first: Double?
        /// The last word of the outgoing ends a timed lyric line, held past its singing
        var timed = false
        var pickup = false
        var singing: Singing?
        /// Also usable before the incoming scan returns. An echo needs a beat with no words in it.
        var quietTail: Double?

        /// Both songs' singing is known
        var known: Bool { first != nil && last != nil }

        var firstSung: Double? { singing?.into.first?.lowerBound ?? first }

        /// The longest blend ending at the tail's end after which the incoming's first word follows the outgoing's
        /// last, nil where either is unknown
        func longest(rate: Double) -> Double? {
            guard let first, let last else { return nil }
            let room = first + last + slack(rate)
            guard let singing, let quietTail else { return room }
            return min(room, quietTail + (singing.into.first?.lowerBound ?? singing.intro))
        }

        /// The incoming's first word starts no earlier than the outgoing's last ends within `frames`, less the slack,
        /// in output frames, `out` and `into` mapping tail and intro frames to them, true where either is unknown
        func apart(tail: Double, frames: Double = .infinity, out: (Double) -> Double, into: (Double) -> Double, rate: Double) -> Bool {
            guard let first, let last else { return true }
            let end = tail - last
            let played = out(end)
            guard timed else { return into(first) >= min(played, frames) }
            // Limit a held line in both clocks so a tempo ramp can't hide a whole word.
            let allowance = slack(rate)
            return into(first) >= min(max(played - allowance, out(end - allowance)), frames)
        }

        private func slack(_ rate: Double) -> Double {
            timed ? sungSlackSeconds * rate : 0
        }
    }

    /// All the sung stretches in both scans, before the decks change speed.
    struct Singing {
        let out: [Range<Double>]
        let into: [Range<Double>]
        let intro: Double

        /// Positions on the gain curves of the final outgoing word and first incoming word.
        func boundaries(start: Double, frames: Double, decks: Automix.Decks?) -> (last: Double, first: Double) {
            let end = (out.last?.upperBound ?? 0) - start
            let begin = into.first?.lowerBound ?? intro
            return ((decks?.outgoing.playedFrames(end) ?? end) / frames, (decks?.incoming.playedFrames(begin) ?? begin) / frames)
        }

        /// Walk both lists in played time so a pickup or tempo ramp can't hide a clash.
        func clash(start: Double, frames: Double, decks: Decks?) -> Bool {
            var i = 0, j = 0
            while i < out.count, out[i].upperBound <= start { i += 1 }
            guard i < out.count, j < into.count else { return false }
            var first = decks?.incoming.playedFrames(into[j].lowerBound) ?? into[j].lowerBound
            var outEnd = decks?.outgoing.playedFrames(out[i].upperBound - start) ?? (out[i].upperBound - start)
            while true {
                if first >= frames { return false }
                if outEnd <= first {
                    i += 1
                    while i < out.count, out[i].upperBound <= start { i += 1 }
                    guard i < out.count else { return false }
                    outEnd = decks?.outgoing.playedFrames(out[i].upperBound - start) ?? (out[i].upperBound - start)
                    continue
                }
                let since = out[i].lowerBound - start
                let from = decks?.outgoing.playedFrames(since) ?? since
                if from >= frames { return false }
                if (decks?.incoming.playedFrames(into[j].upperBound) ?? into[j].upperBound) > from { return true }
                j += 1
                guard j < into.count else { return false }
                first = decks?.incoming.playedFrames(into[j].lowerBound) ?? into[j].lowerBound
            }
        }
    }
}

extension Automix.Voices {
    /// Lyric times belong to the song. The two scans start after different trims.
    init(_ sung: Sung, tail: Automix.Analysis, intro: Automix.Analysis, tailEnd: Double, introStart: Double, rate: Double) {
        let picked = sung.current?.enumerated().lazy.filter { $0.element.lowerBound < tailEnd }.max { $0.element.upperBound < $1.element.upperBound }
        let line = picked?.element
        let lyric = line.map { max(((tailEnd - $0.upperBound) * rate).rounded(), 0) }
        let exactEnd = picked.flatMap { i, _ in
            sung.currentExactEnds.flatMap { $0.indices.contains(i) ? $0[i] : nil }
        } ?? false
        // Only held line-timed endings get slack, and never enough to swallow a short word.
        timed = !exactEnd && (line.map { min(tailEnd, $0.upperBound) - max(0, $0.lowerBound) > Automix.sungSlackSeconds } ?? false)
        let end = Double(tail.frames)
        let after = tail.voice.map { if case .sung(_, let last) = $0 { max(end - last, 0) } else { end } }
        last = lyric ?? after
        let opening = sung.next?.lazy.filter { $0.upperBound > introStart }.map(\.lowerBound).min().map {
            max((($0 - introStart) * rate).rounded(), 0)
        }
        var before = intro.voice.map { if case .sung(let first, _) = $0 { max(first, 0) } else { Double(intro.frames) } }
        first = opening ?? before
        let tick = rate / MusicCues.ticks
        pickup = (opening ?? .infinity) <= tick || intro.cues?.opensWithSinging == true
        quietTail = last.map { min($0, after ?? $0) }
        var incoming: [Range<Double>] = []
        if let introCues = intro.cues {
            let boundary = tail.cues == nil ? intro.vocalBoundary(rate: rate, ending: false) : nil
            if tail.cues != nil || boundary != nil {
                incoming = introCues.vocals(rate: rate, frames: intro.frames, lyrics: sung.next, origin: introStart)
                if let span = incoming.first, let start = boundary ?? intro.vocalBoundary(rate: rate, ending: false),
                   (opening ?? .infinity) >= start, span.lowerBound < start, start + intro.energyInterval < span.upperBound {
                    incoming[0] = start..<span.upperBound
                    before = start
                    first = start
                    pickup = false
                }
            }
        }
        var spans: [Range<Double>] = []
        if let tailCues = tail.cues {
            // A line can linger after the singing, so only trim that hold if we heard the last word in this line.
            var words = sung.current
            if timed, let line, let after, case .sung = tail.voice, let i = picked?.offset {
                let heardEnd = tailEnd - after / rate
                if line.lowerBound < heardEnd, heardEnd < line.upperBound {
                    words?[i] = line.lowerBound..<max(heardEnd, min(tailEnd, line.upperBound) - Automix.sungSlackSeconds)
                }
            }
            spans = tailCues.vocals(rate: rate, frames: tail.frames, lyrics: words, origin: tailEnd - end / rate)
            if let span = spans.last, let stop = tail.vocalBoundary(rate: rate, ending: true),
               line.map({ $0.upperBound <= tailEnd - (end - stop) / rate }) ?? true,
               span.lowerBound < stop - tail.energyInterval, stop < span.upperBound {
                spans[spans.count - 1] = span.lowerBound..<stop
                last = min(lyric ?? .infinity, end - stop)
            }
            quietTail = end - (spans.last?.upperBound ?? 0)
        }
        guard tail.cues != nil, intro.cues != nil else {
            // A late scan mustn't let incomplete lyrics hide the singer on the other deck.
            if tail.cues != nil {
                last = quietTail
                timed = false
            }
            if intro.cues != nil, let opening, let before {
                first = min(opening, before)
            }
            return
        }
        singing = Automix.Singing(out: spans, into: incoming, intro: Double(intro.frames))
    }

    /// Keep the words on the louder deck where possible. A clash rules the blend out altogether.
    func cost(tail: Double, start: Double, frames: Double, decks: Automix.Decks?, rate: Double) -> Double? {
        // Landing a bar early mustn't cut the last word off. The decoder reads whole frames.
        if let quietTail, tail - quietTail > start + (decks?.outgoing.songFrames(frames) ?? frames).rounded() { return nil }
        guard let singing else {
            return apart(
                tail: tail, frames: frames, out: { decks?.outgoing.playedFrames($0 - start) ?? $0 - start },
                into: { decks?.incoming.playedFrames($0) ?? $0 }, rate: rate
            ) ? 0 : nil
        }
        guard frames > 0 else { return nil }
        let (lastWord, firstWord) = singing.boundaries(start: start, frames: frames, decks: decks)
        // Don't rescue a longer blend by burying either singer in the quiet end of a fade.
        if lastWord > firstWord && (lastWord > 0.75 || firstWord < 0.25) { return nil }
        if lastWord >= firstWord, singing.clash(start: start, frames: frames, decks: decks) { return nil }
        return max(0, lastWord - 0.5) + max(0, 0.5 - firstWord)
    }
}

extension Automix.Analysis {
    /// Apple's instrument ranges can span a fade all the way into silence. Keep a cell of padding.
    fileprivate func vocalBoundary(rate: Double, ending: Bool) -> Double? {
        guard let cues, cues.detail >= .instruments else { return nil }
        let step = energyInterval
        guard step > 0 else { return nil }
        let end = Double(frames)
        let quiet = quietEdge(below: -45, ending: ending)
        guard quiet >= rate, quiet < end else { return nil }
        return ending ? end - quiet + step : quiet - step
    }
}
