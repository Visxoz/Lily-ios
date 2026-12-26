import Foundation

/// Plans a blend on the bar or beat, both items stretched onto one beat clock and two voices kept apart, and mixes it
/// by trading bass, sweeping filters or echoing out
enum Automix {
    /// The outgoing item's end analysed, the model's window, room for the longest blend and the music before it, which
    /// sets its loud level
    static let tailSeconds = 30.0
    /// The incoming item's start analysed, for its build, voice and beats
    static let introSeconds = 30.0
    /// The most song seconds either deck plays through a synced blend, as the beat model's grid spans no more
    static let spanSeconds = BeatMel.seconds
    /// An unsynced blend's shortest and longest
    static let minSeconds = 3.0
    static let maxSeconds = 12.0
    /// Below these an item is blended over half of itself at most without a beat
    static let shortTailSeconds = 20.0, shortIntroSeconds = maxSeconds
    /// 2.5 ms steps, so two items' beats, each fitted within a step, line up within 5 ms, short of a flam
    static let hopsPerSecond = 400
    /// How far under its loudest an intro is still building, in dB, half the amplitude
    static let quietDB: Float = 6
    /// The least a fade-out falls a second, in dB, a level that holds is the music, however soft
    static let fadeDBPerSecond: Float = 1
    /// How long a level must hold to count as held, so a slow fade's wavering doesn't
    static let heldSeconds = 5
    /// How much quieter than a later second a second may be within a fade, in dB, any more is the music's own bars
    static let swellDB: Float = 3
    /// How far under the loud level a held level is a noise floor a fade ends in, as tape hiss, in dB
    static let hissDB: Float = 30
    /// How far under the loud level a fade-out ends, at least, in dB, an item ending above it stops
    static let fadedDB: Float = 20
    /// The furthest the two items' beats may drift apart over a blend played as they are, in beats
    static let maxDrift = 0.1
    /// The widest folded tempo gap met on the clock, as a ratio less 1, the stretch's own 30 percent
    static let maxGap = 0.3
    /// Synced blends are whole phrases of these many bars, longest first
    static let phrases = [16, 8, 4]
    /// Bars of the clock before the ramp and after it, at most
    static let leadBars = 4, settleBars = 2
    /// The ramp's steepest in BPM per bar, the steeper one where no gentle one fits a phrase, then the steepest, tried
    /// only where no gentler blend fits on the bar or the beat
    static let slope = 2.5, steepSlope = 5.0, rescueSlope = 10.0
    /// How far off its own speed a voice sung over half gain may run, as a ratio, the stretch smears a singer past it
    static let sungStretch = 0.2
    /// The most bars a blend runs where either song's singing is unknown or the keys are apart with no bass trade to hold
    static let unsungBars = 4
    static let barBeats = 4.0
    /// The share of an item's energy that must be bass for it to carry bass
    static let bassShare = 0.15
    /// How close to its loud level an item ending without a fade ends, in dB, for it to stop hard
    static let hardDB: Float = 6
    /// The most beats an echo out replaces
    static let echoBeats = 4.0
    /// How far the incoming item's first word may come before the outgoing's timed last line ends, in seconds, as
    /// line-timed lyrics hold each line until the next, past its singing
    static let sungSlackSeconds = 1.5
    /// Where the bass splits from the rest
    static let bassHz = 160.0
    /// The low-pass whose remainder is the highs, snares and hats, gentle as a steep split found fewer beats and
    /// more wrong ones
    static let highHz = 2_000.0
    /// The bass trade's length with no beat to time it
    static let tradeSeconds = 0.5

    static func sanePeriod(rate: Double) -> ClosedRange<Double> {
        (60 * rate / 600)...(60 * rate / 15)
    }

    /// `period` halved or doubled to the octave nearest `to` on a log scale, as an item in double time still lands on
    /// every other beat
    static func fold(_ period: Double, to: Double) -> Double {
        var period = period
        let high = to * 2.0.squareRoot()
        let low = to / 2.0.squareRoot()
        while period > high { period /= 2 }
        while period < low, period <= Double.greatestFiniteMagnitude / 2 { period *= 2 }
        return period
    }
}
