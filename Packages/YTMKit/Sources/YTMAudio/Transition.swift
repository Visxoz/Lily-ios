/// How the next item follows the current one
public enum Transition: Equatable, Sendable {
    case gapless
    /// A fade of this many seconds, along this curve
    case crossfade(Double, FadeCurve)
    /// A blend planned from both items' sound
    case automix

    /// How long before the current item's end the move can begin, in song time, silence cut included, so the next
    /// item must be queued at least this early
    public var reach: Double {
        switch self {
        case .gapless: 0
        case .crossfade(let seconds, _): seconds + AudioPlayer.silenceTrimSeconds
        // Room for the longest blend and the music before it, and for the beat model to answer for both songs
        case .automix: Automix.tailSeconds + AudioPlayer.silenceTrimSeconds + PlaybackEngine.beatModelSeconds
        }
    }
}

/// How a plain crossfade trades one item's level for the other's
public enum FadeCurve: Equatable, Sendable {
    /// Keeps the sum about as loud throughout
    case equalPower
    case linear
    /// Eases in and out, an S-curve
    case smooth
}

/// Where the two songs of a blend are sung, in song seconds, by their timed lyrics, nil where unknown, only Automix
/// reads it, to keep two voices apart
public struct Sung: Equatable, Sendable {
    public let current: [Range<Double>]?
    public let next: [Range<Double>]?
    public let currentExactEnds: [Bool]?

    public init(current: [Range<Double>]? = nil, next: [Range<Double>]? = nil, currentExactEnds: [Bool]? = nil) {
        self.current = current
        self.next = next
        self.currentExactEnds = current.flatMap { Self.normalisedExactEnds(currentExactEnds, count: $0.count) }
    }

    public static func normalisedExactEnds(_ flags: [Bool]?, count: Int) -> [Bool]? {
        guard let flags, flags.count == count, flags.contains(true) else { return nil }
        return flags
    }
}
