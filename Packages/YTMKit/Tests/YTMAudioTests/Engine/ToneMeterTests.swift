import Foundation
import Testing
@testable import YTMAudio

/// A tone whose chroma is the profile of its key
func keyTone(_ tonic: Int, minor: Bool = false, cents: Float = 0) -> Automix.Tone {
    let profile = minor ? Automix.Tone.minor : Automix.Tone.major
    return Automix.Tone(chroma: (0..<12).map { profile[($0 - tonic + 12) % 12] }, cents: cents)
}

struct ToneMeterTests {
    /// Mono through a meter in uneven pieces as decoders hand them
    private func measured(_ samples: [Float], rate: Double = Fixtures.rate) throws -> Automix.Tone? {
        let meter = try #require(ToneMeter(rate: rate))
        Fixtures.feed(samples) { meter.add(mono: $0, count: $1) }
        return meter.tone()
    }

    private func harmony(_ out: Automix.Tone?, _ next: Automix.Tone?) -> Automix.Harmony {
        Automix.harmony(out: out?.key, next: next?.key)
    }

    /// C, F, G and C major triads around middle C for two and a half seconds each, sharp by cents and sped up by speed
    private func cadence(cents: Double, speed: Double = 1, rate: Double = Fixtures.rate) -> [Float] {
        let chords: [[Double]] = [[60, 64, 67], [60, 65, 69], [59, 62, 67], [60, 64, 67]]
        let length = Int(2.5 * rate)
        return chords.flatMap { notes in
            let hz = notes.map { 440 * pow(2, ($0 - 69 + cents / 100) / 12) * speed }
            return (0..<length).map { n in Float(hz.reduce(0) { $0 + 0.2 * sin(2 * .pi * $1 * Double(n) / rate) }) }
        }
    }

    // YouTube's AAC decodes at 44100 Hz and the FFT size follows the rate
    @Test(arguments: [44_100, Fixtures.rate, 96_000])
    func readsADetunedCadencesKeyAndTuning(rate: Double) throws {
        let tone = try #require(try measured(cadence(cents: 30, rate: rate), rate: rate))
        let key = try #require(tone.key)
        #expect(key.tonic == 0 && !key.minor && key.confident, "\(rate) Hz \(key)")
        #expect(abs(tone.cents - 30) < 3, "\(rate) Hz \(tone.cents) cents")
    }

    @Test func readsASemitoneUpWhenSpedUpByOne() throws {
        let tone = try #require(try measured(cadence(cents: 30, speed: pow(2, 1.0 / 12))))
        let key = try #require(tone.key)
        #expect(key.tonic == 1 && !key.minor && key.confident, "\(key)")
        #expect(abs(tone.cents - 30) < 3, "\(tone.cents) cents")
    }

    @Test func hearsNoKeyInNoise() throws {
        for seed in UInt32(1)...4 {
            let tone = try measured(Fixtures.noise(frames: 12 * Int(Fixtures.rate), seed: seed))
            #expect(tone?.key?.confident == false, "seed \(seed)")
        }
    }

    @Test func hearsNothingInSilence() throws {
        #expect(try measured([Float](repeating: 0, count: 96_000)) == nil)
    }

    @Test func leavesHumUnderTheSoundEndOut() throws {
        // 20 s of D sharp quieter than silence after the cadence, as a tail is fed past its sound end
        let hum = (0..<20 * Int(Fixtures.rate)).map { Float(0.0007 * sin(2 * .pi * 311.13 * Double($0) / Fixtures.rate)) }
        let key = try #require(try measured(cadence(cents: 0) + hum)?.key)
        #expect(key.tonic == 0 && !key.minor && key.confident, "\(key)")
    }

    @Test func staysSureOfAKeyWhoseRunnerUpIsItsRelative() throws {
        // C major and A minor alike share the notes, C and G do not
        let blend = { (other: Automix.Tone) in
            Automix.Tone(chroma: zip(keyTone(0).chroma, other.chroma).map { $0 + 0.95 * $1 }, cents: 0)
        }
        #expect(try #require(blend(keyTone(9, minor: true)).key).confident)
        #expect(try #require(blend(keyTone(7)).key).confident == false)
    }

    @Test func agreesWhereTheWheelSaysSoInTune() {
        let c = keyTone(0)
        #expect(harmony(c, c) == .agree)
        #expect(harmony(c, keyTone(7)) == .agree)
        #expect(harmony(c, keyTone(9, minor: true)) == .agree)
        #expect(harmony(c, keyTone(1)) == .apart)
        #expect(harmony(keyTone(0, cents: 45), keyTone(1, cents: -45)) == .agree)
    }

    @Test func detunesPast35CentsOffASemitoneWhateverTheKeys() {
        let c = keyTone(0)
        #expect(harmony(c, keyTone(0, cents: 34)) == .agree)
        #expect(harmony(c, keyTone(0, cents: 36)) == .detuned)
        #expect(harmony(c, keyTone(1, cents: 40)) == .detuned, "apart as well")
    }

    @Test func leavesHarmonyUnknownWithoutTwoConfidentKeys() {
        #expect(harmony(nil, keyTone(0)) == .unknown)
        #expect(harmony(keyTone(0), nil) == .unknown)
        #expect(harmony(Fixtures.flatTone, keyTone(0)) == .unknown)
    }

    @Test func staysConfidentThroughAQuietFadeOutAndNoiseTail() throws {
        // 15 s of quiet out-of-key wash and hiss 30 dB below the cadence, still above the silence gate
        let wash = [61.0, 63, 66, 68, 70].map { 440 * pow(2, ($0 - 69) / 12) }
        let draw = Fixtures.white(1)
        let tail = (0..<15 * Int(Fixtures.rate)).map { n in
            Float(wash.reduce(0) { $0 + 0.006 * sin(2 * .pi * $1 * Double(n) / Fixtures.rate) }) + 0.02 * draw()
        }
        let key = try #require(try measured(cadence(cents: 0) + tail)?.key)
        #expect(key.tonic == 0 && !key.minor && key.confident, "\(key)")
    }

    @Test func readsAPureDiatonicScaleConfidently() throws {
        let scale = Automix.Tone(chroma: [1, 0, 1, 0, 1, 1, 0, 1, 0, 1, 0, 1], cents: 0)
        let key = try #require(scale.key)
        #expect(key.tonic == 0 && !key.minor && key.confident, "\(key)")
    }

    @Test func treatsDiagonalCamelotKeysAsApart() {
        let c = keyTone(0)
        #expect(harmony(c, keyTone(2, minor: true)) == .apart)
        #expect(harmony(c, keyTone(4, minor: true)) == .apart)
        #expect(harmony(c, keyTone(9, minor: true)) == .agree)
        #expect(harmony(c, keyTone(7)) == .agree)
        #expect(harmony(c, keyTone(5)) == .agree)
    }

    @Test func ignoresNonFiniteSamples() throws {
        var samples = cadence(cents: 0)
        samples[samples.count / 2] = .infinity
        let key = try #require(try measured(samples)?.key)
        #expect(key.tonic == 0 && !key.minor && key.confident, "\(key)")
        #expect(try measured([Float](repeating: .infinity, count: 48_000)) == nil)
    }

    @Test func staysSafeOnExtremeFiniteSamples() throws {
        // Extreme finite peaks below Float32 square overflow must normalise cleanly without NaN
        let huge = cadence(cents: 0).map { $0 * 1e17 }
        let tone = try #require(try measured(huge))
        #expect(tone.cents.isFinite && tone.chroma.allSatisfy(\.isFinite))
        #expect(tone.key?.tonic == 0 && tone.key?.minor == false && tone.key?.confident == true)
        // Samples that overflow Float32 inside the FFT magnitude must be ignored safely rather than returning NaN
        #expect(try measured(cadence(cents: 0).map { $0 * 1e35 }) == nil)
    }
}
