import Foundation
import Testing
@testable import YTMAudio

struct SingingReaderTests {
    @Test(arguments: [8_000, 22_050, 44_100, 48_000, 96_000, 192_000, 352_800, 384_000])
    func keepsTheTimingAndTrimsAtTheSourceRate(rate: Int) throws {
        let buffer = try #require(MusicSamples(rate: Double(rate), frames: rate * 2))
        Fixtures.feed([Float](repeating: 0.25, count: rate * 2)) { buffer.add($0, count: $1) }
        let result = try #require(buffer.finish(frames: rate))
        #expect(MusicReading.rates.contains(result.rate))
        if MusicReading.rates.contains(Double(rate)) { #expect(result.rate == Double(rate)) }
        #expect(result.mono.count == Int(result.rate))
        #expect(abs(result.mono[result.mono.count / 2] - 0.25) < 0.001)
    }

    @Test func onlyChecksUncertainVocalsAndIgnoresAnIsolatedSpike() throws {
        var scores = [Float](repeating: 0, count: 250)
        scores[124] = 1
        let quiet = try VocalActivity(events: scores, seconds: 10)
        #expect(!quiet.needsVocals)
        #expect(try quiet.cues(vocals: nil).vocals(rate: 1, frames: 10).isEmpty)
        scores.replaceSubrange(100..<150, with: repeatElement(0.6, count: 50))
        let clear = try VocalActivity(events: scores, seconds: 10)
        #expect(!clear.needsVocals)
        let spans = try clear.cues(vocals: nil).vocals(rate: 1, frames: 10)
        #expect(spans == [3.9..<6.1])
    }

    @Test func checksWeakVocalsAndKeepsTheFirstPassIfTheSecondFails() throws {
        let weak = try VocalActivity(events: [Float](repeating: 0.1, count: 250), seconds: 10)
        #expect(weak.needsVocals)
        // Zero-padding past the 10 s clip shouldn't eat into the singing in the last 400 ms.
        let kind = VocalSpectrum.Kind.vocals
        let valid = Int((10 * Double(kind.rate) / Double(kind.hop)).rounded(.up))
        var padded = [Float](repeating: 0, count: kind.outputCount)
        for i in 0..<valid { padded[i] = 0.4 }
        #expect(try weak.cues(vocals: padded).vocals(rate: 1, frames: 10) == [0..<10])
        #expect(throws: VocalError.unavailable) { try weak.cues(vocals: nil) }

        let agreement = [Float](repeating: 0.4, count: VocalSpectrum.Kind.vocals.outputCount)

        let uncertain = try VocalActivity(events: [Float](repeating: 0.18, count: 850), seconds: 34)
        #expect(try uncertain.cues(vocals: nil).detail == .provisional)
        #expect(try uncertain.cues(vocals: agreement).detail == .singing)
        #expect(try uncertain.cues(vocals: nil).vocals(rate: 1, frames: 34) == [0..<34])
        let quiet = [Float](repeating: 0, count: agreement.count)
        #expect(try uncertain.cues(vocals: quiet).vocals(rate: 1, frames: 34) == [0..<4.1])
    }

    @Test func rejectsBrokenInputMissingModelsAndCancelledReads() async {
        let missing = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let reader = SingingReader(eventsURL: missing, vocalsURL: nil)
        #expect(!reader.wantsStereo)
        let mono = [Float](repeating: 0, count: 22_050)
        let audio = VocalAudio(mono: mono, side: nil, rate: 22_050)
        for invalid in [VocalAudio(mono: mono, side: [], rate: 22_050), VocalAudio(mono: mono, side: nil, rate: .nan),
                        VocalAudio(mono: [.nan] + mono, side: nil, rate: 22_050)] {
            await #expect(throws: VocalError.invalidAudio) { try await reader.read(invalid) }
        }
        await #expect(throws: VocalError.unavailable) { try await reader.read(audio) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reader.read(audio)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func treatsNonFiniteSamplesAsNotQuietAcrossOverloads() {
        #expect(VocalAudio.isQuiet([Float](repeating: 0, count: 64)))
        #expect(VocalAudio.isQuiet(AnySequence([Float](repeating: 0, count: 64))))
        for sample: Float in [.nan, .infinity, -.infinity] {
            let samples: [Float] = [0, sample, 0]
            #expect(!VocalAudio.isQuiet(samples))
            #expect(!samples.withUnsafeBufferPointer(VocalAudio.isQuiet))
            #expect(!VocalAudio.isQuiet(AnySequence(samples)))
        }
    }
}
