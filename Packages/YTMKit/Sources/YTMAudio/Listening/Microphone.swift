import AVFAudio

/// The sound around the phone as growing signatures
public enum Microphone {
    /// Seconds between signatures, and to the last
    private static let step = 3.0
    private static let limit = 12.0

    /// Keeps the microphone on until `take` returns or its last signature is made. Each is of everything heard so far,
    /// and one not taken in time gives way to the next. The audio session has to allow recording already
    @concurrent
    public static func listen<T: Sendable>(
        _ take: @escaping @Sendable (AsyncStream<AudioSignature>) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let (signatures, sink) = AsyncStream.makeStream(of: AudioSignature.self, bufferingPolicy: .bufferingNewest(1))
        guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32,
              !format.isInterleaved || format.channelCount == 1, let ear = Ear(sink: sink)
        else { throw AudioFailure.microphone }
        // A quarter second at a time, as taps go to 0.4 s and longer means fewer wakes
        let frames = AVAudioFrameCount(format.sampleRate / 4)
        let (listening, end) = AsyncStream.makeStream(of: Void.self)
        sink.onTermination = { _ in end.finish() }
        do {
            if #available(iOS 27, *) {
                try input.installAudioTap(onBus: 0, bufferSize: frames, format: nil) { buffer, _ in
                    buffer.withUnsafeAudioBufferList { ear.hear($0, frames: buffer.frameLength, rate: buffer.format.sampleRate) }
                }
            } else {
                input.installTap(onBus: 0, bufferSize: frames, format: nil) { buffer, _ in
                    ear.hear(buffer.audioBufferList, frames: Int(buffer.frameLength), rate: buffer.format.sampleRate)
                }
            }
            engine.prepare()
            try engine.start()
        } catch {
            throw AudioFailure.microphone
        }
        // Another device's rate stops the engine for good
        let changes = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { change in
            if (change.object as? AVAudioEngine)?.isRunning != true { sink.finish() }
        }
        defer { NotificationCenter.default.removeObserver(changes) }
        if !engine.isRunning { sink.finish() }
        // An input that never gives a buffer says nothing
        DispatchQueue.global().asyncAfter(deadline: .now() + limit + 2) { sink.finish() }
        async let taken: T = {
            defer { end.finish() }
            return try await take(signatures)
        }()
        for await _ in listening {}
        input.removeTap(onBus: 0)
        engine.stop()
        return try await taken
    }

    /// `@unchecked`: only the tap touches it, a buffer at a time
    private final class Ear: @unchecked Sendable {
        private var resampler: Resampler?
        private let maker: SignatureMaker
        private let sink: AsyncStream<AudioSignature>.Continuation
        private var due = step

        init?(sink: AsyncStream<AudioSignature>.Continuation) {
            guard let maker = SignatureMaker() else { return nil }
            self.maker = maker
            self.sink = sink
        }

        /// The first channel alone, as the phone's microphone has one
        func hear(_ list: UnsafePointer<AudioBufferList>, frames: Int, rate: Double) {
            guard due <= limit, let sound = list.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else { return }
            // The input's rate can change until the engine starts, so only a buffer's own is sure
            guard let resampler = resampler ?? Resampler(from: rate, to: SignatureMaker.rate) else { return sink.finish() }
            self.resampler = resampler
            resampler.add(sound, count: frames, maker.add)
            guard maker.seconds >= due else { return }
            sink.yield(maker.signature)
            due += step
            if due > limit { sink.finish() }
        }
    }
}
