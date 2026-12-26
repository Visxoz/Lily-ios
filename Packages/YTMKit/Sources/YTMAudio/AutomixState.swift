/// What Automix knows of the songs playing, sent only as it changes, so a view works out the rest from the player's
/// `currentTime`
public struct AutomixState: Equatable, Sendable {
    /// The item heard, the incoming one from a blend's first moment
    public let id: String
    /// Nil until a steady beat is found in it
    public let bpm: Double?
    /// The queued item's, nil with none queued yet
    public let nextBPM: Double?
    public let stage: Stage

    public enum Stage: Equatable, Sendable {
        /// Nothing queued yet, or no blend planned yet
        case waiting
        /// The next follows with no blend by Automix, as in an album played in order
        case unmixed
        /// The item heard leads into this, which can still be replanned
        case planned(Blend)
        /// The item heard is the one coming in
        case blending(Blend)
    }

    /// Positions are in song seconds, as `currentTime` is, and lengths at 1x speed
    public struct Blend: Equatable, Sendable {
        /// Where the outgoing song is as it starts
        public private(set) var start: Double
        public private(set) var seconds: Double
        /// Both play on one beat clock, false where one had no beat to match and is handed over without
        public private(set) var synced: Bool
        /// Nil for one with no steady beat
        public let outgoing: Beat?
        public let incoming: Beat?
        /// Where the incoming song is as it starts
        private let entry: Double
        private let rate: Double
        private(set) var decks: Automix.Decks?

        init(
            start: Double, entry: Double, frames: Int, rate: Double, synced: Bool, decks: Automix.Decks?, outgoing: Beat?, incoming: Beat?
        ) {
            (self.start, self.entry, self.rate, self.synced) = (start, entry, rate, synced)
            (self.decks, self.outgoing, self.incoming) = (decks, outgoing, incoming)
            seconds = Double(frames) / rate
        }

        /// A plain crossfade in its place, for want of a deck
        mutating func crossfade(from frame: Int64, frames: Int64) {
            (start, seconds, synced, decks) = (Double(frame) / rate, Double(frames) / rate, false, nil)
        }

        /// From 0 to 1, by where the incoming song has got to
        public func progress(at time: Double) -> Double {
            guard seconds > 0 else { return 1 }
            let song = (time - entry) * rate
            return min(max((decks?.incoming.playedFrames(song) ?? song) / (seconds * rate), 0), 1)
        }

        /// The tempo each song is played at, its own unless stretched to meet the other
        public func bpm(at progress: Double) -> (outgoing: Double?, incoming: Double?) {
            let frame = progress * seconds * rate
            return (
                outgoing.map { $0.bpm * (decks?.outgoing.speed(at: frame) ?? 1) },
                incoming.map { $0.bpm * (decks?.incoming.speed(at: frame) ?? 1) }
            )
        }

        /// How far past a beat each song is, by where the incoming one has got to
        public func phase(at time: Double) -> (outgoing: Double?, incoming: Double?) {
            let frame = progress(at: time) * seconds * rate
            let left = start + (decks?.outgoing.songFrames(frame) ?? frame) / rate
            return (outgoing?.phase(at: left), incoming?.phase(at: time))
        }

        /// Over once the incoming song is heard to `frame`, within the frame a deck rounds by
        func isOver(by frame: Int64) -> Bool {
            let length = seconds * rate
            return Double(frame) + 1 >= entry * rate + (decks?.incoming.songFrames(length) ?? length)
        }
    }

    /// A song's steady beat over the part Automix read
    public struct Beat: Equatable, Sendable {
        private let period: Double
        private let first: Double
        private let span: ClosedRange<Double>

        /// `beats` in frames counted from song second `start`, nil without them or off any real tempo
        init?(_ beats: Automix.Beats?, from start: Double, frames: Int, rate: Double) {
            guard let beats, Automix.sanePeriod(rate: rate).contains(beats.period) else { return nil }
            period = beats.period / rate
            first = start + beats.first / rate
            span = start...(start + Double(frames) / rate)
        }

        public var bpm: Double { 60 / period }

        /// How far past a beat this song is at `time`, from 0 to under 1, nil outside the part read
        public func phase(at time: Double) -> Double? {
            guard span.contains(time) else { return nil }
            let beats = (time - first) / period
            return beats - beats.rounded(.down)
        }
    }
}
