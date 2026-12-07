extension Automix {
    /// Where the two songs are sung about the blend, in frames: from the outgoing's last word to its tail's end, and
    /// from the incoming's start to its first word.
    struct Voices {
        var last: Double?
        var first: Double?
        /// The last word of the outgoing ends a timed lyric line, held past its singing
        var timed = false

        /// The longest blend, the outgoing played at `speed`, after which the incoming's first word follows the
        /// outgoing's last; nil where either is unknown.
        func longest(speed: Double, rate: Double) -> Double? {
            guard let first, let last else { return nil }
            return first + last / speed + (timed ? sungSlackSeconds * rate : 0)
        }
    }
}

/// Apart, so the memberwise init stays.
extension Automix.Voices {
    /// From `sung`, for a tail ending at `tailEnd` and an intro starting at `introStart`, in song seconds, else from the
    /// voice heard in `tail` and `intro`, no spans or none past the intro's start as good as unknown
    init(_ sung: Sung, tail: Automix.Analysis, intro: Automix.Analysis, tailEnd: Double, introStart: Double, rate: Double) {
        let lyric = sung.current?.map(\.upperBound).max().map { max((tailEnd - $0) * rate, 0) }
        timed = lyric != nil
        last = lyric ?? tail.voice.map { if case .sung(_, let last) = $0 { Double(tail.frames) - last } else { Double(tail.frames) } }
        first = sung.next?.filter { $0.upperBound > introStart }.map(\.lowerBound).min().map { max(($0 - introStart) * rate, 0) }
            ?? intro.voice.map { if case .sung(let first, _) = $0 { first } else { Double(intro.frames) } }
    }
}
