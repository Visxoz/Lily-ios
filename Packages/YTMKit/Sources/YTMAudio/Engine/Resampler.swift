import AudioToolbox
import CoreAudio

/// Mono floats from one rate to another through AudioToolbox's converter at high quality, each frame out keeping
/// the time of the input's
final class Resampler {
    private let converter: AudioConverterRef
    private let output: UnsafeMutablePointer<Float>
    private let list: UnsafeMutableAudioBufferListPointer
    /// The input the converter takes next, valid through one `add`
    private var input: (samples: UnsafeMutablePointer<Float>?, count: Int) = (nil, 0)
    private var ended = false
    private static let capacity = 4_096
    /// What the input proc answers once the input handed in is out, wait in ASCII
    private static let noDataNow: OSStatus = 0x7761_6974

    init?(from rate: Double, to target: Double) {
        func mono(_ rate: Double) -> AudioStreamBasicDescription {
            AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
            )
        }
        var (from, to) = (mono(rate), mono(target))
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
    func add(_ samples: UnsafeMutablePointer<Float>, count: Int, _ body: (UnsafePointer<Float>, Int) -> Void) {
        input = (samples, count)
        drain(body)
        input = (nil, 0)
    }

    /// The input has ended, so the filter gives up what it holds
    func finish(_ body: (UnsafePointer<Float>, Int) -> Void) {
        ended = true
        drain(body)
    }

    private func drain(_ body: (UnsafePointer<Float>, Int) -> Void) {
        while true {
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(Self.capacity * MemoryLayout<Float>.size), mData: output)
            var frames = UInt32(Self.capacity)
            let status = AudioConverterFillComplexBuffer(
                converter, Self.feed, Unmanaged.passUnretained(self).toOpaque(), &frames, list.unsafeMutablePointer, nil
            )
            if frames > 0 {
                body(output, Int(frames))
            }
            // Only a full fill may leave more to come
            guard status == noErr, frames == UInt32(Self.capacity) else { return }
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
            return ended ? noErr : Self.noDataNow
        }
        data.pointee.mNumberBuffers = 1
        data.pointee.mBuffers = AudioBuffer(
            mNumberChannels: 1, mDataByteSize: UInt32(input.count * MemoryLayout<Float>.size), mData: samples
        )
        count.pointee = UInt32(input.count)
        input = (nil, 0)
        return noErr
    }
}
