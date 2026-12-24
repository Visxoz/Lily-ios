import Accelerate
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

    /// Cached 48 kHz concert-pitch cadence shared across tests that modify or append to it
    private static let baseCadence = cadence(cents: 0)

    /// C, F, G and C major triads around middle C for two and a half seconds each, sharp by cents and sped up by speed
    private static func cadence(cents: Double, speed: Double = 1, rate: Double = Fixtures.rate) -> [Float] {
        let chords: [(Double, Double, Double)] = [(60, 64, 67), (60, 65, 69), (59, 62, 67)]
        let length = Int(2.5 * rate)
        var samples = [Float](repeating: 0, count: length * 4)
        let angular = 2 * Double.pi / rate
        for (chordIndex, notes) in chords.enumerated() {
            let w0 = 440 * pow(2, (notes.0 - 69 + cents / 100) / 12) * speed * angular
            let w1 = 440 * pow(2, (notes.1 - 69 + cents / 100) / 12) * speed * angular
            let w2 = 440 * pow(2, (notes.2 - 69 + cents / 100) / 12) * speed * angular
            let base = chordIndex * length
            Fixtures.each(0..<length) { n in
                let dn = Double(n)
                samples[base + n] = Float(0.2 * (sin(w0 * dn) + sin(w1 * dn) + sin(w2 * dn)))
            }
        }
        // Fourth chord repeats the opening C major triad identically
        samples.replaceSubrange((3 * length)..<(4 * length), with: samples[0..<length])
        return samples
    }

    private func scaled(_ samples: [Float], by factor: Float) -> [Float] {
        var out = [Float](repeating: 0, count: samples.count)
        var gain = factor
        vDSP_vsmul(samples, 1, &gain, &out, 1, vDSP_Length(samples.count))
        return out
    }

    // YouTube's AAC decodes at 44100 Hz and the FFT size follows the rate
    @Test(arguments: [44_100, Fixtures.rate, 96_000])
    func readsADetunedCadencesKeyAndTuning(rate: Double) throws {
        let tone = try #require(try measured(Self.cadence(cents: 30, rate: rate), rate: rate))
        let key = try #require(tone.key)
        #expect(key.tonic == 0 && !key.minor && key.confident, "\(rate) Hz \(key)")
        #expect(abs(tone.cents - 30) < 3, "\(rate) Hz \(tone.cents) cents")
    }

    @Test func readsASemitoneUpWhenSpedUpByOne() throws {
        let tone = try #require(try measured(Self.cadence(cents: 30, speed: pow(2, 1.0 / 12))))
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
        let humFrames = 20 * Int(Fixtures.rate)
        let base = Self.baseCadence
        var samples = [Float](repeating: 0, count: base.count + humFrames)
        samples.replaceSubrange(0..<base.count, with: base)
        let angular = 2 * Double.pi * 311.13 / Fixtures.rate
        Fixtures.each(0..<humFrames) { n in
            samples[base.count + n] = Float(0.0007 * sin(angular * Double(n)))
        }
        let key = try #require(try measured(samples)?.key)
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
        let angular = 2 * Double.pi / Fixtures.rate
        let w0 = 440 * pow(2, (61.0 - 69) / 12) * angular
        let w1 = 440 * pow(2, (63.0 - 69) / 12) * angular
        let w2 = 440 * pow(2, (66.0 - 69) / 12) * angular
        let w3 = 440 * pow(2, (68.0 - 69) / 12) * angular
        let w4 = 440 * pow(2, (70.0 - 69) / 12) * angular
        let tailFrames = 15 * Int(Fixtures.rate)
        let base = Self.baseCadence
        var samples = [Float](repeating: 0, count: base.count + tailFrames)
        samples.replaceSubrange(0..<base.count, with: base)
        var rng = Fixtures.WhiteNoise(seed: 1)
        Fixtures.each(0..<tailFrames) { n in
            let dn = Double(n)
            let tone = Float(0.006 * (sin(w0 * dn) + sin(w1 * dn) + sin(w2 * dn) + sin(w3 * dn) + sin(w4 * dn)))
            let hiss = 0.02 * rng.next()
            samples[base.count + n] = tone + hiss
        }
        let key = try #require(try measured(samples)?.key)
        #expect(key.tonic == 0 && !key.minor && key.confident, "\(key)")
    }

    @Test func readsAPureDiatonicScaleConfidently() throws {
        let scale = Automix.Tone(chroma: [1, 0, 1, 0, 1, 1, 0, 1, 0, 1, 0, 1], cents: 0)
        let key = try #require(scale.key)
        #expect(key.tonic == 0 && !key.minor && key.confident, "\(key)")
    }

    @Test func agreesOneStepRoundTheWheelWhateverTheMode() {
        // D minor and E minor sit a step either side of C, C minor and G minor three and two
        let c = keyTone(0)
        #expect(harmony(c, keyTone(2, minor: true)) == .agree)
        #expect(harmony(c, keyTone(4, minor: true)) == .agree)
        #expect(harmony(c, keyTone(9, minor: true)) == .agree)
        #expect(harmony(c, keyTone(7)) == .agree)
        #expect(harmony(c, keyTone(5)) == .agree)
        #expect(harmony(c, keyTone(0, minor: true)) == .apart)
        #expect(harmony(c, keyTone(7, minor: true)) == .apart)
        #expect(harmony(c, keyTone(2)) == .apart)
    }

    @Test func ignoresNonFiniteSamples() throws {
        var samples = Self.baseCadence
        samples[samples.count / 2] = .infinity
        let key = try #require(try measured(samples)?.key)
        #expect(key.tonic == 0 && !key.minor && key.confident, "\(key)")
        #expect(try measured([Float](repeating: .infinity, count: 48_000)) == nil)
    }

    @Test func staysSafeOnExtremeFiniteSamples() throws {
        // Extreme finite peaks below Float32 square overflow must normalise cleanly without NaN
        let huge = scaled(Self.baseCadence, by: 1e17)
        let tone = try #require(try measured(huge))
        #expect(tone.cents.isFinite && tone.chroma.allSatisfy(\.isFinite))
        #expect(tone.key?.tonic == 0 && tone.key?.minor == false && tone.key?.confident == true)
        // Samples that overflow Float32 inside the FFT magnitude must be ignored safely rather than returning NaN
        #expect(try measured(scaled(Self.baseCadence, by: 1e35)) == nil)
    }
}
