extension Automix {
    /// Where the two songs are sung about the blend, in frames, from the outgoing's last word to its tail's end, and
    /// from the incoming's start to its first word
    struct Voices {
        var last: Double?
        var first: Double?
        /// The last word of the outgoing ends a timed lyric line, held past its singing
        var timed = false

        /// Both songs' singing is known
        var known: Bool { first != nil && last != nil }

        /// The longest blend ending at the tail's end after which the incoming's first word follows the outgoing's
        /// last, nil where either is unknown
        func longest(rate: Double) -> Double? {
            guard let first, let last else { return nil }
            return first + last + slack(rate)
        }

        /// The incoming's first word starts no earlier than the outgoing's last ends within `frames`, less the slack,
        /// in output frames, `out` and `into` mapping tail and intro frames to them, true where either is unknown
        func apart(tail: Double, frames: Double = .infinity, out: (Double) -> Double, into: (Double) -> Double, rate: Double) -> Bool {
            guard let first, let last else { return true }
            return into(first) >= min(out(tail - last) - slack(rate), frames)
        }

        private func slack(_ rate: Double) -> Double {
            timed ? sungSlackSeconds * rate : 0
        }
    }
}

/// Apart, so the memberwise init stays
extension Automix.Voices {
    /// From `sung`, for a tail ending at `tailEnd` and an intro starting at `introStart`, in song seconds, else from the
    /// voice heard in `tail` and `intro`, no spans or none past the intro's start as good as unknown
    init(_ sung: Sung, tail: Automix.Analysis, intro: Automix.Analysis, tailEnd: Double, introStart: Double, rate: Double) {
        let lyric = sung.current?.map(\.upperBound).max().map { max((tailEnd - $0) * rate, 0) }
        timed = lyric != nil
        last = lyric ?? tail.voice.map { if case .sung(_, let last) = $0 { max(Double(tail.frames) - last, 0) } else { Double(tail.frames) } }
        first = sung.next?.filter { $0.upperBound > introStart }.map(\.lowerBound).min().map { max(($0 - introStart) * rate, 0) }
            ?? intro.voice.map { if case .sung(let first, _) = $0 { max(first, 0) } else { Double(intro.frames) } }
    }
}
