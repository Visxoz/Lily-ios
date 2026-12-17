#if canImport(MusicUnderstanding)
import AVFoundation
import MusicUnderstanding
#endif
import Testing
@testable import YTMAudio

struct MusicSamplesTests {
    @Test(arguments: [8_000, 22_050, 44_100, 48_000, 96_000, 384_000])
    func trimsBothChannelsAtTheSameSourceFrame(rate: Int) throws {
        let samples = try #require(MusicSamples(rate: Double(rate), frames: 2 * rate, stereo: true))
        let piece = 1_001
        var scratch = [Float](repeating: 0, count: piece)
        scratch.withUnsafeMutableBufferPointer { buffer in
            guard let mix = buffer.baseAddress else { return }
            Fixtures.feed([Float](repeating: 0.625, count: 2 * rate), piece: piece) { left, count in
                mix.update(repeating: 0.25, count: count)
                samples.add(mix, count: count)
                samples.addSide(left: left, replacingMono: mix, count: count)
            }
        }
        let audio = try #require(samples.finish(frames: rate))
        let side = try #require(audio.side)
        #expect(audio.rate == (MusicReading.rates.contains(Double(rate)) ? Double(rate) : 44_100))
        try #require(audio.mono.count == Int(audio.rate) && side.count == audio.mono.count)
        let middle = audio.mono.count / 2
        #expect(abs(audio.mono[middle] + side[middle] - 0.625) < 0.001)
        #expect(abs(audio.mono[middle] - side[middle] + 0.125) < 0.001)
    }

    @Test(arguments: [44_099, 44_101, 44_117, 1_322_997])
    func acceptsOddFrameCountsAtTheEventModelsRate(count: Int) throws {
        let expected = Int((Double(count) * 16_000 / 44_100).rounded())
        let channel = try #require(MusicSamples.Channel(from: 44_100, to: 16_000, capacity: expected))
        Fixtures.feed([Float](repeating: 0.25, count: count), piece: 8_192) { channel.add($0, count: $1) }
        let result = try #require(channel.finish(limit: expected))
        #expect((expected - 1...expected).contains(result.count))
    }

    @Test(arguments: [8_000.0, 44_100.0, 96_000.0])
    func alignsResampledOnsetsInNativeFrames(nativeRate: Double) async throws {
        let audio = VocalAudio(mono: clicks(120, seconds: 12, rate: 44_100), side: nil, rate: 44_100)
        let meter = await audio.meter()
        let seed = Automix.Beats(period: nativeRate / 2, first: 0.15 * nativeRate, downbeat: 1.15 * nativeRate)
        let grid = try #require(meter.beats(frames: meter.frames, seed: seed, seedRate: nativeRate))
        #expect(abs(grid.first / nativeRate - 0.125) < 0.01)
        #expect(grid.period == seed.period)
        let downbeat = try #require(grid.downbeat)
        #expect(abs((downbeat - grid.first) / nativeRate - 1) < 0.0001)
    }

    @Test func recoversLocalPhaseCancellationWithoutChangingStereo() {
        let left = [Float](repeating: 0.5, count: 1_024)
        let silence = [Float](repeating: 0, count: left.count)
        let audio = VocalAudio(mono: left + silence, side: silence + left, rate: 48_000)
        #expect(audio.detectionMix == left + left)
        #expect(audio.mono == left + silence && audio.side == silence + left)
    }

    @Test func rejectsNonFiniteModelInputs() {
        #expect(!MusicReading.valid([0, .infinity]))
        #expect(!MusicReading.valid([.nan, 0]))
        #expect(!MusicReading.valid([]))
        #expect(MusicReading.valid([0.2, -0.5]))
    }

    @Test func boundsTheWindowAndKeepsMonoWhenTheSideIsIncomplete() throws {
        #expect(MusicSamples(rate: .nan, frames: 1) == nil)
        #expect(MusicSamples(rate: 48_000, frames: 35 * 48_000, stereo: true) == nil)
        let samples = try #require(MusicSamples(rate: 48_000, frames: 4, stereo: true))
        var mix: [Float] = [1, 2, 3, 4, 5]
        let left: [Float] = [1, 1, 1]
        samples.add(mix, count: mix.count)
        samples.addSide(left: left, replacingMono: &mix, count: left.count)
        #expect(samples.finish(frames: .max) == nil)
        let audio = try #require(samples.finish(frames: 4))
        #expect(audio.mono == [1, 2, 3, 4] && audio.side == nil)
    }
}

#if canImport(MusicUnderstanding)
struct MusicReaderTests {
    @Test func ignoresNearlyCoincidentBeatTimes() throws {
        guard #available(iOS 27, *) else { return }
        var beats = (0..<18).map { CMTime(value: 1, timescale: Int32.max - Int32($0)) }
        beats += [time(8), time(16), time(24)]
        let reading = try #require(MusicReader.reading(
            seconds: 30, ranges: [:], measuredVocals: true, phrases: [], beats: beats, bars: []
        ))
        #expect(reading.seed?.beats(rate: 48_000, from: 0, within: 1_440_000) == nil)
    }

    private func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1_000)
    }

    private func span(_ start: Double, _ end: Double) -> CMTimeRange {
        CMTimeRange(start: time(start), duration: time(end - start))
    }

    @Test(arguments: [22_050.0, 44_100.0, 48_000.0])
    func fillsTheMonoBufferAtTheDecodedRate(rate: Double) async throws {
        guard #available(iOS 27, *) else { return }
        let samples: [Float] = Array(repeating: 0.5, count: Int(rate)) + [-0.5, 0, 0.25, 1]
        let audio = try MusicReader.Audio(samples, rate: rate)
        #expect(!audio.complete)
        var copied: [Float] = []
        for await buffer in audio.buffers {
            #expect(buffer.format.sampleRate == rate)
            #expect(buffer.format.channelCount == 1)
            #expect(buffer.frameLength == (copied.isEmpty ? Int(rate) : 4))
            buffer.withUnsafeAudioBufferList { list in
                let channel = list.pointee.mBuffers
                copied.append(contentsOf: UnsafeRawBufferPointer(start: channel.mData, count: Int(channel.mDataByteSize)).bindMemory(to: Float.self))
            }
        }
        #expect(audio.complete && copied == samples)
    }

    @Test func keepsInstrumentSpansAndOnlyInteriorPhraseStarts() throws {
        guard #available(iOS 27, *) else { return }
        let reading = try #require(MusicReader.reading(
            seconds: 12, ranges: [.vocal: [span(1, 3), span(7, 10)], .bass: [span(2, 5)], .drum: [span(3, 12)]],
            measuredVocals: true, phrases: [span(0.25, 4), span(4, 8), span(4, 8), .invalid, span(8, 12), span(12, 15)],
            beats: [], bars: []
        ))
        #expect(reading.cues == MusicCues(seconds: 12, vocals: [1..<3, 7..<10], bass: [2..<5], drums: [3..<12], phrases: [4, 8]))
        #expect(reading.seed == nil)
    }

    @Test func distinguishesAnInstrumentalFromMissingOrUnusableVocals() throws {
        guard #available(iOS 27, *) else { return }
        func read(_ ranges: [CMTimeRange]?, measured: Bool) -> MusicReading? {
            var instruments: [InstrumentActivityResult.Instrument: [CMTimeRange]] = [.drum: [span(0, 10)]]
            instruments[.vocal] = ranges
            return MusicReader.reading(seconds: 10, ranges: instruments, measuredVocals: measured, phrases: [], beats: [], bars: [])
        }
        #expect(read(nil, measured: false) == nil)
        #expect(read([], measured: false) == nil)
        #expect(read([.invalid, span(3, 3), span(11, 12)], measured: true) == nil)
        let instrumental = try #require(read(nil, measured: true))
        #expect(instrumental.cues == MusicCues(seconds: 10, vocals: [], bass: [], drums: [0..<10], phrases: []))
    }

    @Test func seedsFromDistinctBeatsAndBarsInsideTheWindow() throws {
        guard #available(iOS 27, *) else { return }
        let beats = (0..<24).map { Double($0) / 2 }
        let bars = [0.0, 2, 4, 6, 8, 10]
        let stray: [CMTime] = [.invalid, .indefinite, time(-1), time(12), time(14), time(2)]
        let reading = try #require(MusicReader.reading(
            seconds: 12, ranges: [:], measuredVocals: true, phrases: [],
            beats: stray + beats.reversed().map(time), bars: stray + bars.map(time)
        ))
        let seed = try #require(reading.seed)
        #expect(seed.times == beats)
        #expect(seed.downbeats == bars)
    }

    @Test func honoursCancellationBeforePreparingAudio() async {
        guard #available(iOS 27, *) else { return }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MusicReader().read([], rate: 0)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
#endif
