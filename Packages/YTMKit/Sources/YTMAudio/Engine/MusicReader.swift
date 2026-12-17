#if canImport(MusicUnderstanding)
import AVFoundation
import MusicUnderstanding
import Synchronization

/// One session per decoded window, so all its times share the first sample's origin.
@available(iOS 27.0, macOS 27.0, *)
struct MusicReader: MusicReadingSource {
    private struct Unavailable: Error {}

    var detail: MusicCues.Detail {
        MusicReading.allowsRefinement ? .phrases : .instruments
    }

    @concurrent
    func read(_ mono: [Float], rate: Double, rhythm: Bool = true) async throws -> MusicReading {
        try Task.checkCancellation()
        guard MusicReading.allowsPrediction else { throw Unavailable() }
        let level = detail
        let audio = try Audio(mono, rate: rate)
        let seconds = Double(mono.count) / rate
        let session = MusicUnderstandingSession(audioProvider: audio.buffers)
        let result = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            var types: Set<AnalysisType> = [.instrumentActivity]
            if level == .phrases {
                types.insert(.structure)
                if rhythm { types.insert(.rhythm) }
            }
            return try await session.analyze(for: types)
        } onCancel: {
            Task { await session.cancel() }
        }
        try Task.checkCancellation()
        guard audio.complete, let instruments = result.instrumentActivity else { throw Unavailable() }
        // A broad vocal range can include an instrumental opening. Keep the range for clash checks.
        var measured = false, samples = 0, strong = 0
        for point in instruments.activity[.vocal] ?? [] {
            let time = point.time.seconds
            guard (0..<seconds).contains(time), (0...1).contains(point.value) else { continue }
            measured = true
            if time >= 0.6 { break }
            samples += 1
            if point.value >= 0.5 { strong += 1 }
        }
        // A partial session can still give us useful vocals. Leave it open to a later upgrade.
        let complete = level == .phrases && result.structure != nil && (!rhythm || result.rhythm != nil)
        guard let reading = Self.reading(
            seconds: seconds, ranges: instruments.ranges, measuredVocals: measured,
            phrases: result.structure?.phrases ?? [], beats: result.rhythm?.beats ?? [], bars: result.rhythm?.bars ?? [],
            detail: complete ? .phrases : .instruments, confidentOpening: samples >= 4 && strong > samples / 2
        ) else { throw Unavailable() }
        return reading
    }

    /// Supply a second at a time so the session doesn't need a second copy of the whole window.
    final class Audio: Sendable {
        private let mono: [Float]
        private let format: AVAudioFormat
        private let cursor = Mutex(0)

        init(_ mono: [Float], rate: Double) throws {
            guard MusicReading.rates.contains(rate), MusicReading.valid(mono),
                  let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { throw Unavailable() }
            self.format = format
            self.mono = mono
        }

        var complete: Bool { cursor.withLock { $0 == mono.count } }

        var buffers: AsyncStream<AVReadOnlyAudioPCMBuffer> {
            AsyncStream(unfolding: { [self] in
                guard !Task.isCancelled else { return nil }
                return cursor.withLock { start in
                    guard start < mono.count else { return nil }
                    let end = min(start + Int(format.sampleRate), mono.count)
                    let buffer = try? AVReadOnlyAudioPCMBuffer(format: format, frameCapacity: end - start) { list in
                        try mono[start..<end].withUnsafeBytes { samples in
                            guard let source = samples.baseAddress, let target = list.pointee.mBuffers.mData else { throw Unavailable() }
                            target.copyMemory(from: source, byteCount: samples.count)
                            list.pointee.mBuffers.mDataByteSize = UInt32(samples.count)
                        }
                    }
                    if buffer != nil { start = end }
                    return buffer
                }
            })
        }
    }

    static func reading(
        seconds: Double, ranges: [InstrumentActivityResult.Instrument: [CMTimeRange]], measuredVocals: Bool,
        phrases: [CMTimeRange], beats: [CMTime], bars: [CMTime], detail: MusicCues.Detail = .phrases, confidentOpening: Bool = false
    ) -> MusicReading? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        func span(_ range: CMTimeRange) -> Range<Double>? {
            guard range.isValid else { return nil }
            let start = range.start.seconds, end = range.end.seconds
            guard start.isFinite, end.isFinite, start < end, start < seconds, end > 0 else { return nil }
            return start..<end
        }
        func times(_ stamps: [CMTime]) -> [Double] {
            Set(stamps.lazy.map(\.seconds).filter { (0..<seconds).contains($0) }).sorted()
        }
        let vocalRanges = ranges[.vocal] ?? []
        let vocals = vocalRanges.compactMap(span)
        // An instrumental still has a vocal activity trace. A missing analysis tells us nothing.
        guard !vocals.isEmpty || (vocalRanges.isEmpty && measuredVocals) else { return nil }
        let starts = Set(phrases.compactMap(span).map(\.lowerBound)).sorted().dropFirst().filter { $0 > 0 }
        guard let cues = MusicCues(
            seconds: seconds, vocals: vocals, bass: (ranges[.bass] ?? []).compactMap(span),
            drums: (ranges[.drum] ?? []).compactMap(span), phrases: starts, detail: detail, confidentOpening: confidentOpening
        ) else { return nil }
        return MusicReading(cues: cues, seed: Automix.seed(times: times(beats), downbeats: times(bars)))
    }
}
#endif
