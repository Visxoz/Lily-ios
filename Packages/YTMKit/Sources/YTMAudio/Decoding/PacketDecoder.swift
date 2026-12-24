import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Cuts the codec's padding at both ends, so gapless joins are exact. One decoder serves every codec AudioToolbox
/// has, Opus, AAC, FLAC and ALAC alike, through its converter, as AVAudioConverter won't decode ALAC
final class PacketDecoder {
    enum Supply: Equatable {
        /// At least one.
        case frames(Int)
        /// More of the file has to arrive first.
        case waiting
        case ended
    }

    struct SourceState {
        var packets: PacketIndex
        /// Bytes of the file on disk.
        var available: Int64
        /// No more packets will come, so the end's padding is known.
        var complete: Bool
        var trailingFrames: Int64
    }

    let sampleRate: Double
    let channelCount: Int
    /// The item frame of the next frame to take.
    private(set) var position: Int64 = 0

    /// 80 ms: a fresh Opus decoder takes this long to settle (RFC 7845's recommended pre-roll).
    private static let opusPreRoll: Int64 = 3_840
    /// AudioToolbox's Opus decoder drops the 2.5 ms of overlap that libopus leaves to the pre-skip, so it
    /// runs this far ahead of the codec's own timeline. `PacketDecoderTests` holds it to that.
    static let opusDecoderDelay: Int64 = 120
    private static let outputCapacity = 8_192
    private static let inputPackets = 64
    /// 64 × 1,536 bytes outgrows any packet, whose size the index holds in 16 bits
    private static let inputCapacity = inputPackets * 1_536
    /// What the input proc answers while the next packet's bytes are still to come, wait in ASCII
    private static let noDataNow: OSStatus = 0x7761_6974
    /// What the input proc answers once a packet taken alone is out, done in ASCII
    private static let packetOut: OSStatus = 0x646F_6E65

    /// A fresh one for every seek: AudioToolbox's Opus decoder drops its first 2.5 ms only when new, not after a reset.
    private var converter: AudioConverterRef
    private var converterUsed = false
    private let formats: Formats
    private let cookie: Data?
    private let input: UnsafeMutableRawPointer
    private let descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>
    /// Each channel's frames one after the other
    private let pcm: UnsafeMutablePointer<Float>
    private let output: UnsafeMutableAudioBufferListPointer
    /// The input proc said the packets ended, since the last restart
    private var inputEnded = false
    /// ALAC's decoder gives no error for a damaged packet, only no frames, so its packets go in alone to be counted
    private let packetsAlone: Bool
    /// Where the packet taken alone ends, until the converter asks for the next
    private var packetEnd: Int64?
    /// The next file offset and the bytes still waiting in `input` for it
    private var readAhead: (offset: Int64, bytes: Range<Int>)?
    private let file: FileHandle
    /// Decoded frames before the item's first: the leading frames, less what AudioToolbox drops itself.
    private let itemOffset: Int64
    private let preRoll: Int64
    private let leadingFrames: Int64
    private var nextPacket = 0
    /// Counted from the file's first packet, less what AudioToolbox drops.
    private var outputFrame: Int64 = 0
    private var dropBefore: Int64 = 0
    /// A seek to decoded frame `target`, from `from`, waiting for its packet to be listed.
    private var seeking: (target: Int64, from: Int64)?
    /// The frames of `output` ready to take.
    private var carry = 0..<0
    private var ended = false
    private var failures = 0

    private typealias Formats = (input: AudioStreamBasicDescription, output: AudioStreamBasicDescription)
    /// What the input proc is handed through its context, for one fill
    private typealias Feeding = (decoder: PacketDecoder, state: SourceState)

    /// Every source gives one or two channels, so they come out as they go in
    init(source format: SourceFormat, file: FileHandle) throws {
        let channels = Int(format.description.mChannelsPerFrame)
        formats = (format.description, Self.pcmDescription(sampleRate: format.sampleRate, channels: UInt32(channels)))
        cookie = format.cookie
        // Made before anything is allocated, as a throw here skips deinit
        guard let converter = Self.converter(formats, cookie: cookie) else { throw AudioFailure.unsupported }
        self.converter = converter
        sampleRate = format.sampleRate
        channelCount = channels
        self.file = file
        packetsAlone = format.description.mFormatID == kAudioFormatAppleLossless
        input = .allocate(byteCount: Self.inputCapacity, alignment: 16)
        descriptions = .allocate(capacity: Self.inputPackets)
        pcm = .allocate(capacity: channels * Self.outputCapacity)
        output = AudioBufferList.allocate(maximumBuffers: channels)
        let delay = format.isOpus ? Self.opusDecoderDelay : 0
        leadingFrames = format.leadingFrames
        itemOffset = max(format.leadingFrames - delay, 0)
        preRoll = if format.isOpus {
            Self.opusPreRoll
        } else if format.framesDecodeAlone {
            0
        } else {
            2 * Int64(format.description.mFramesPerPacket)
        }
        seek(to: 0)
    }

    deinit {
        AudioConverterDispose(converter)
        input.deallocate()
        descriptions.deallocate()
        pcm.deallocate()
        free(output.unsafeMutablePointer)
    }

    private static let opusWarmed = Mutex(false)

    /// Loads AudioToolbox's Opus plug-in once per process so the first song doesn't stall on AudioConverterNew
    static func warmOpus() {
        let first = opusWarmed.withLock { warmed in
            guard !warmed else { return false }
            warmed = true
            return true
        }
        guard first else { return }
        let input = SourceFormat.opusDescription(channels: 2)
        let output = pcmDescription(sampleRate: input.mSampleRate, channels: input.mChannelsPerFrame)
        if let converter = converter((input, output), cookie: nil) {
            AudioConverterDispose(converter)
        }
    }

    private static func pcmDescription(sampleRate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved, mBytesPerPacket: 4,
            mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0
        )
    }

    /// Nil when AudioToolbox has no decoder for the format or refuses its cookie
    private static func converter(_ formats: Formats, cookie: Data?) -> AudioConverterRef? {
        var (input, output) = formats
        var made: AudioConverterRef?
        guard AudioConverterNew(&input, &output, &made) == noErr, let converter = made else { return nil }
        let status = cookie?.withUnsafeBytes { bytes in
            bytes.baseAddress.map { AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, UInt32(bytes.count), $0) } ?? noErr
        } ?? noErr
        guard status == noErr else {
            AudioConverterDispose(converter)
            return nil
        }
        return converter
    }

    private func restart(at packet: Int, frame start: Int64) throws {
        readAhead = nil
        if converterUsed {
            // AudioToolbox's Opus decoder only drops its 2.5 ms overlap when freshly created, not after a reset
            if formats.input.mFormatID == kAudioFormatOpus || AudioConverterReset(converter) != noErr {
                guard let fresh = Self.converter(formats, cookie: cookie) else { throw AudioFailure.unsupported }
                AudioConverterDispose(converter)
                converter = fresh
            }
            converterUsed = false
            inputEnded = false
            packetEnd = nil
        }
        nextPacket = packet
        outputFrame = start
    }

    /// In frames, nil until every packet is listed
    func length(of state: SourceState) -> Int64? {
        state.complete ? max(state.packets.firstFrame + state.packets.frames - leadingFrames - state.trailingFrames, 0) : nil
    }

    /// Exact to the item frame: decodes from before it with a pre-roll and drops the frames ahead of it.
    func seek(to frame: Int64) {
        readAhead = nil
        position = max(frame, 0)
        let target = min(position, Int64.max - itemOffset) + itemOffset
        seeking = (target, max(target - preRoll, 0))
        carry = 0..<0
        ended = false
        failures = 0
    }

    /// The codec frame a pending seek needs its first packet from.
    var seekingFrom: Int64? { seeking?.from }

    /// Carries on in `packets`, listed from the file's start, from the packet `old` would have given next
    /// Seek times are rounded so frames are recounted, which may move the position by milliseconds but keeps the end's trim exact
    func follow(_ packets: PacketIndex, from old: PacketIndex) {
        readAhead = nil
        guard seeking == nil else { return }
        guard nextPacket < old.count, let index = packets.index(ofOffset: old[nextPacket].offset) else {
            seek(to: position)
            return
        }
        let shift = packets.start(of: index) - old.start(of: nextPacket)
        nextPacket = index
        outputFrame += shift
        dropBefore += shift
        position += shift
    }

    /// Valid until the next call.
    func samples(_ channel: Int) -> UnsafePointer<Float> {
        UnsafePointer(pcm + min(channel, channelCount - 1) * Self.outputCapacity + carry.lowerBound)
    }

    func consume(_ count: Int) {
        carry = carry.lowerBound + count..<carry.upperBound
        position += Int64(count)
    }

    func supply(_ source: @autoclosure () -> SourceState) throws -> Supply {
        if !carry.isEmpty {
            return .frames(carry.count)
        }
        if ended {
            return .ended
        }
        // A partly used block needs no fresh snapshot of the packet index
        let state = source()
        if !state.complete { readAhead = nil }
        let end = length(of: state).map { $0 + itemOffset } ?? .max
        if let seeking {
            if state.complete, seeking.target >= end {
                ended = true
                return .ended
            }
            guard let (packet, start) = state.packets.packet(holding: seeking.from) else {
                guard state.complete else { return .waiting }
                ended = true
                return .ended
            }
            try restart(at: packet, frame: start)
            dropBefore = seeking.target
            self.seeking = nil
        }
        while true {
            for channel in 0..<channelCount {
                output[channel] = AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: UInt32(Self.outputCapacity * MemoryLayout<Float>.size),
                    mData: pcm + channel * Self.outputCapacity
                )
            }
            var frames = UInt32(Self.outputCapacity)
            var feeding: Feeding = (self, state)
            converterUsed = true
            let status = withUnsafeMutablePointer(to: &feeding) {
                AudioConverterFillComplexBuffer(converter, Self.feed, $0, &frames, output.unsafeMutablePointer, nil)
            }
            let failed = status != noErr && status != Self.noDataNow && status != Self.packetOut
            let first = outputFrame
            let count = Int64(frames)
            // The frames before a failed packet still come out
            if failed {
                try recover(state, decoded: first + count)
            } else if status == Self.packetOut, let end = packetEnd {
                packetEnd = nil
                outputFrame += count
                // A packet short of its frames is damaged, so the next keeps its time
                failures = outputFrame < end ? failures + 1 : 0
                guard failures <= 3 else { throw AudioFailure.damaged }
                outputFrame = max(outputFrame, end)
            } else {
                failures = 0
                outputFrame += count
            }
            let start = max(first, dropBefore)
            let stop = min(first + count, end)
            if stop > start {
                carry = Int(start - first)..<Int(stop - first)
                position = start - itemOffset
                // The final trimmed block is still available until consumed. No further fill is needed.
                ended = stop == end
                return .frames(carry.count)
            }
            if failed {
                continue
            }
            if (count == 0 && inputEnded) || first + count >= end {
                ended = true
                return .ended
            }
            if count == 0, status != Self.packetOut {
                return .waiting
            }
        }
    }

    /// Never captures, as AudioToolbox calls it as C
    private static let feed: AudioConverterComplexInputDataProc = { _, packets, data, descriptions, context in
        guard let feeding = context?.assumingMemoryBound(to: Feeding.self) else { return kAudio_ParamError }
        return feeding.pointee.decoder.nextBuffer(feeding.pointee.state, packets: packets, data: data, descriptions: descriptions)
    }

    /// One bad packet should not end the song; several in a row mean the file is broken.
    private func recover(_ state: SourceState, decoded: Int64) throws {
        // Frames out since the last restart make this failure the first again
        failures = decoded > outputFrame ? 1 : failures + 1
        guard failures <= 3 else { throw AudioFailure.damaged }
        // Where frames decode alone only the failed one is lost, the rest of its batch if it fails again at once
        if preRoll == 0, failures == 1, let failed = state.packets.packet(holding: decoded), failed.index < nextPacket {
            try restart(at: failed.index + 1, frame: failed.start + Int64(state.packets[failed.index].frames))
        } else {
            try restart(at: nextPacket, frame: state.packets.start(of: nextPacket))
        }
    }

    /// No packets and no error end the stream, the status of our own stops the fill until more bytes come
    private func nextBuffer(
        _ source: SourceState, packets count: UnsafeMutablePointer<UInt32>, data: UnsafeMutablePointer<AudioBufferList>,
        descriptions given: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?
    ) -> OSStatus {
        count.pointee = 0
        // The converter asks for more only once it has given every frame it was handed
        guard packetEnd == nil else { return Self.packetOut }
        let packets = source.packets
        // The last packet listed waits for the next or for the end, as only then is its padding known.
        let usable = source.complete ? packets.count : packets.count - 1
        guard nextPacket < usable else { return stop(source) }
        let first = Int64(packets[nextPacket].offset)
        var taken = 0
        var span = 0
        let limit = min(usable - nextPacket, packetsAlone ? 1 : Self.inputPackets)
        while taken < limit {
            let entry = packets[nextPacket + taken]
            let start = Int64(entry.offset) - first
            let end = start + Int64(entry.size)
            // One read takes the batch, so each packet must lie after the last; a damaged file's may not, and start a
            // batch of their own.
            guard start >= span, first + end <= source.available, end <= Int64(Self.inputCapacity) else { break }
            descriptions[taken] = AudioStreamPacketDescription(
                mStartOffset: start, mVariableFramesInPacket: 0, mDataByteSize: UInt32(entry.size)
            )
            taken += 1
            span = Int(end)
        }
        // A complete file has every byte it will have, so a packet past its end is where the sound stops.
        guard taken > 0, let bytes = readPackets(source, at: first, size: span) else { return stop(source) }
        // Handed as a fill starts, so every frame out before it is counted
        if packetsAlone {
            packetEnd = outputFrame + Int64(packets[nextPacket].frames)
        }
        given?.pointee = descriptions
        data.pointee.mNumberBuffers = 1
        data.pointee.mBuffers = AudioBuffer(mNumberChannels: formats.input.mChannelsPerFrame, mDataByteSize: UInt32(span), mData: bytes)
        nextPacket += taken
        count.pointee = UInt32(taken)
        return noErr
    }

    /// Read neighbouring ALAC packets together but still give the converter just the one it's expecting
    private func readPackets(_ source: SourceState, at offset: Int64, size: Int) -> UnsafeMutableRawPointer? {
        let buffer = UnsafeMutableRawBufferPointer(start: input, count: Self.inputCapacity)
        if packetsAlone, source.complete {
            let next = offset + Int64(size)
            if let cached = readAhead, cached.offset == offset, cached.bytes.count >= size {
                let start = cached.bytes.lowerBound
                let after = start + size
                readAhead = after < cached.bytes.upperBound ? (next, after..<cached.bytes.upperBound) : nil
                return input.advanced(by: start)
            }
            readAhead = nil
            var span = size
            let limit = min(source.packets.count, nextPacket + Self.inputPackets)
            for index in nextPacket + 1..<limit {
                let packet = source.packets[index]
                let end = span + Int(packet.size)
                guard Int64(packet.offset) == offset + Int64(span), end <= Self.inputCapacity,
                      offset + Int64(end) <= source.available else { break }
                span = end
            }
            if span > size, file.readBytes(at: offset, count: span, into: buffer) {
                readAhead = (next, size..<span)
                return input
            }
            // A short read further on shouldn't cost us a good packet here
        }
        return file.readBytes(at: offset, count: size, into: buffer) ? input : nil
    }

    private func stop(_ source: SourceState) -> OSStatus {
        guard source.complete else { return Self.noDataNow }
        inputEnded = true
        return noErr
    }
}
