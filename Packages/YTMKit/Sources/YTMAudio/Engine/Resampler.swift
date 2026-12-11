import AudioToolbox
import CoreAudio

/// What the input proc answers once the input handed in is out, wait in ASCII
private let resamplerNoDataNow: OSStatus = 0x7761_6974
/// Upper bound on frames converted per input callback so byte counts never overflow UInt32
private let resamplerMaxPackets = Int(UInt32.max) / MemoryLayout<Float>.size

/// Builds a high-quality PCM sample rate converter, planar when stereo so channels match decoder buffers
private func makeRateConverter(from source: Double, to target: Double, channels: UInt32) -> AudioConverterRef? {
    guard source > 0, target > 0, source.isFinite, target.isFinite else { return nil }
    let flags = channels > 1 ? kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved : kAudioFormatFlagsNativeFloatPacked
    func pcm(_ rate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0
        )
    }
    var (from, to) = (pcm(source), pcm(target))
    var made: AudioConverterRef?
    guard AudioConverterNew(&from, &to, &made) == noErr, let converter = made else { return nil }
    // Normal priming, the default, already cancels the filter's delay, measured within half a frame
    var quality = UInt32(kAudioConverterQuality_High)
    guard AudioConverterSetProperty(
        converter, kAudioConverterSampleRateConverterQuality, UInt32(MemoryLayout<UInt32>.size), &quality
    ) == noErr else {
        AudioConverterDispose(converter)
        return nil
    }
    return converter
}

/// Mono floats from one rate to another through AudioToolbox's converter at high quality, each frame out keeping
/// the time of the input's
final class Resampler {
    private let converter: AudioConverterRef
    private let output: UnsafeMutablePointer<Float>
    private let list: UnsafeMutableAudioBufferListPointer
    /// The input the converter takes next, valid through one `add`
    private var input: (samples: UnsafePointer<Float>?, count: Int) = (nil, 0)
    private var ended = false
    private static let capacity = 4_096

    init?(from rate: Double, to target: Double) {
        guard let converter = makeRateConverter(from: rate, to: target, channels: 1) else { return nil }
        self.converter = converter
        output = .allocate(capacity: Self.capacity)
        list = AudioBufferList.allocate(maximumBuffers: 1)
    }

    deinit {
        AudioConverterDispose(converter)
        output.deallocate()
        free(list.unsafeMutablePointer)
    }

    /// Resamples `count` frames, handing `body` each run out
    func add(_ samples: UnsafePointer<Float>, count: Int, _ body: (UnsafePointer<Float>, Int) -> Void) {
        guard count > 0, !ended else { return }
        input = (samples, count)
        drain(body)
        input = (nil, 0)
    }

    /// The input has ended, so the filter gives up what it holds
    func finish(_ body: (UnsafePointer<Float>, Int) -> Void) {
        guard !ended else { return }
        ended = true
        drain(body)
    }

    private func drain(_ body: (UnsafePointer<Float>, Int) -> Void) {
        while true {
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(Self.capacity * MemoryLayout<Float>.size), mData: output)
            var frames = UInt32(Self.capacity)
            let before = input.count
            let status = AudioConverterFillComplexBuffer(
                converter, Self.feed, Unmanaged.passUnretained(self).toOpaque(), &frames, list.unsafeMutablePointer, nil
            )
            // Ignore unvalidated frame counts if AudioToolbox fails with an unexpected status
            guard status == noErr || status == resamplerNoDataNow else { return }
            let produced = min(Int(frames), Self.capacity)
            if produced > 0 {
                body(output, produced)
            }
            let progressed = produced > 0 || input.count < before
            // Keep draining while input remains or a full fill may still hold more resampled frames
            guard status == noErr, progressed, produced == Self.capacity || input.count > 0 else { return }
        }
    }

    /// Never captures, as AudioToolbox calls it as C
    private static let feed: AudioConverterComplexInputDataProc = { _, packets, data, _, context in
        guard let context else { return kAudio_ParamError }
        return Unmanaged<Resampler>.fromOpaque(context).takeUnretainedValue().next(packets, data)
    }

    /// No frames and no error end the stream, our own status stops the fill until more are added
    private func next(_ count: UnsafeMutablePointer<UInt32>, _ data: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        guard let samples = input.samples, input.count > 0 else {
            count.pointee = 0
            data.pointee.mNumberBuffers = 1
            data.pointee.mBuffers = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
            return ended ? noErr : resamplerNoDataNow
        }
        // Hand at most what AudioToolbox asks for so large decoder chunks on low-rate streams never drop tail frames
        let taken = min(input.count, max(Int(count.pointee), 1), resamplerMaxPackets)
        data.pointee.mNumberBuffers = 1
        data.pointee.mBuffers = AudioBuffer(
            mNumberChannels: 1, mDataByteSize: UInt32(taken * MemoryLayout<Float>.size), mData: UnsafeMutableRawPointer(mutating: samples)
        )
        count.pointee = UInt32(taken)
        let remaining = input.count - taken
        input = remaining > 0 ? (samples + taken, remaining) : (nil, 0)
        return noErr
    }
}

/// Planar stereo floats from one rate to another through a fixed 32 KB AudioToolbox buffer, pulling lazily from
/// the decoder so cross-rate blends never reallocate or overrun downstream headroom
final class StereoResampler {
    let source: Double
    let target: Double
    /// Output frames handed on since `origin`
    private(set) var position: Int64
    private(set) var ended = false

    private let converter: AudioConverterRef
    private let list: UnsafeMutableAudioBufferListPointer
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private var offset = 0
    private var count = 0
    private var inputEnded = false
    private var input: (channels: Crossfade.Channels, count: Int)?
    private static let capacity = 4_096

    init?(from source: Double, to target: Double, origin: Int64) {
        guard let converter = makeRateConverter(from: source, to: target, channels: 2) else { return nil }
        self.source = source
        self.target = target
        position = origin
        self.converter = converter
        left = .allocate(capacity: Self.capacity)
        right = .allocate(capacity: Self.capacity)
        list = AudioBufferList.allocate(maximumBuffers: 2)
    }

    deinit {
        AudioConverterDispose(converter)
        left.deallocate()
        right.deallocate()
        free(list.unsafeMutablePointer)
    }

    var available: Int { count - offset }

    var channels: Crossfade.Channels {
        (UnsafePointer(left + offset), UnsafePointer(right + offset))
    }

    func consume(_ frames: Int) {
        let taken = min(max(frames, 0), available)
        offset += taken
        position += Int64(taken)
        if offset == count {
            offset = 0
            count = 0
        }
    }

    /// Pulls into the fixed output buffer from `channels`, returning how many input frames the converter consumed
    func fill(from channels: Crossfade.Channels, count inputCount: Int) -> Int {
        guard inputCount > 0, !inputEnded, !ended else { return 0 }
        input = (channels, inputCount)
        let produced = step()
        let consumed = inputCount - (input?.count ?? 0)
        input = nil
        if produced == 0, consumed == 0 { ended = true }
        return consumed
    }

    /// Flushes remaining polyphase tail frames after decoder EOF, marking `ended` once drained
    func flush() {
        guard !ended else { return }
        inputEnded = true
        if step() == 0 { ended = true }
    }

    /// Clears converter state and queued frames to resume cleanly from `origin` after a seek
    func reset(origin: Int64) {
        _ = AudioConverterReset(converter)
        offset = 0
        count = 0
        position = origin
        inputEnded = false
        ended = false
        input = nil
    }

    private func step() -> Int {
        offset = 0
        count = 0
        let bytes = UInt32(Self.capacity * MemoryLayout<Float>.size)
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: left)
        list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: right)
        var frames = UInt32(Self.capacity)
        let status = AudioConverterFillComplexBuffer(
            converter, Self.feed, Unmanaged.passUnretained(self).toOpaque(), &frames, list.unsafeMutablePointer, nil
        )
        guard status == noErr || status == resamplerNoDataNow else {
            ended = true
            return 0
        }
        count = min(Int(frames), Self.capacity)
        return count
    }

    /// Never captures, as AudioToolbox calls it as C
    private static let feed: AudioConverterComplexInputDataProc = { _, packets, data, _, context in
        guard let context else { return kAudio_ParamError }
        return Unmanaged<StereoResampler>.fromOpaque(context).takeUnretainedValue().next(packets, data)
    }

    /// Hands at most what the converter asks for so unconsumed frames stay in the decoder's buffer
    private func next(_ count: UnsafeMutablePointer<UInt32>, _ data: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        guard buffers.count >= 2 else { return kAudio_ParamError }
        guard let current = input, current.count > 0 else {
            count.pointee = 0
            buffers[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
            buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
            return inputEnded ? noErr : resamplerNoDataNow
        }
        let taken = min(current.count, max(Int(count.pointee), 1), resamplerMaxPackets)
        let bytes = UInt32(taken * MemoryLayout<Float>.size)
        buffers[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: UnsafeMutableRawPointer(mutating: current.channels.left))
        buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: UnsafeMutableRawPointer(mutating: current.channels.right))
        count.pointee = UInt32(taken)
        let leftOver = current.count - taken
        input = leftOver > 0 ? ((current.channels.left + taken, current.channels.right + taken), leftOver) : nil
        return noErr
    }
}
