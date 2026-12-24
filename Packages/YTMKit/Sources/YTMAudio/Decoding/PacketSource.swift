import AudioToolbox
import Foundation

/// Lists where each packet lies in the file, so packets are read from the cache file when decoded, not held in memory.
protocol PacketSource: AnyObject {
    /// Nil until the container's header has been read.
    var format: SourceFormat? { get }
    var packets: PacketIndex { get }
    /// Codec frames of padding after the music, known once the last packet is read.
    var trailingFrames: Int64 { get }
    /// Where a seek can start listing packets without the bytes before, from the index before the first packet,
    /// WebM's Cues, MP4's sidx or FLAC's SEEKTABLE
    var seekPoints: [SeekPoint] { get }
    /// Reads the next bytes of the file in order
    func parse(_ bytes: UnsafeRawBufferPointer) throws
    /// How many bytes the parser can pass over in a finished file
    func skipPayload(upTo limit: Int64) -> Int64
    /// A source that lists packets from `point` on, given the bytes from its offset. Its padding is never known,
    /// so only this one, fed from the file's start, ever gives the length.
    func resumed(at point: SeekPoint) -> any PacketSource
}

extension PacketSource {
    func skipPayload(upTo limit: Int64) -> Int64 { 0 }
}

/// A Cluster, fragment or FLAC frame's start, and the codec frame of its first packet
struct SeekPoint {
    let frame: Int64
    let offset: Int64
}

extension Array where Element == SeekPoint {
    /// Ignore points outside the packet index or going backwards in time or in the file.
    mutating func appendSeekPoint(frame: Int64, offset: Int64) {
        guard frame >= 0, UInt32(exactly: offset) != nil else { return }
        if let last, frame <= last.frame || offset <= last.offset { return }
        append(SeekPoint(frame: frame, offset: offset))
    }
}

struct SourceFormat {
    var description: AudioStreamBasicDescription
    /// Only ALAC's decoder needs one
    var cookie: Data? = nil
    /// Codec frames before the music: Opus's pre-skip or AAC's priming.
    var leadingFrames: Int64
    /// The container's stated length in seconds, until the true one is known.
    var duration: Double?

    /// No file plays longer than this; one that says so is damaged.
    static let longestSeconds = 24 * 60 * 60.0

    /// Nil for a stated length no file could have, which the screens couldn't turn into an Int
    static func stated(_ seconds: Double?) -> Double? {
        seconds.flatMap { (0...longestSeconds).contains($0) ? $0 : nil }
    }

    /// Lossless rates outside these leave the engine's buffers empty or huge
    static let losslessRates = 8_000...384_000

    /// The source depths AudioToolbox's lossless decoders take, as their flags
    private static let losslessDepths: [(bits: Int, flags: AudioFormatFlags)] = [
        (16, AudioFormatFlags(kAppleLosslessFormatFlag_16BitSourceData)),
        (20, AudioFormatFlags(kAppleLosslessFormatFlag_20BitSourceData)),
        (24, AudioFormatFlags(kAppleLosslessFormatFlag_24BitSourceData)),
    ]

    static func losslessFlags(bits: Int) throws -> AudioFormatFlags {
        guard let flags = losslessDepths.first(where: { $0.bits == bits })?.flags else { throw AudioFailure.unsupported }
        return flags
    }

    /// Only lossless files have one, read back off their flags
    var bitDepth: Int? {
        guard framesDecodeAlone else { return nil }
        return Self.losslessDepths.first { $0.flags == description.mFormatFlags }?.bits
    }

    var sampleRate: Double { description.mSampleRate }
    var isOpus: Bool { description.mFormatID == kAudioFormatOpus }
    /// Opus always decodes at 48 kHz, including the converter opened for warm-up.
    static let opusRate = 48_000.0

    static func opusDescription(channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: opusRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0
        )
    }

    /// Lossless frames need no pre-roll
    var framesDecodeAlone: Bool { [kAudioFormatFLAC, kAudioFormatAppleLossless].contains(description.mFormatID) }
}

/// Eight bytes a packet, so even an hour's mix indexes in under two megabytes.
struct PacketIndex {
    struct Entry {
        let offset: UInt32
        let size: UInt16
        let frames: UInt16
    }

    /// A day of 20 ms packets. A container can list packets in a few bytes each, so a damaged one could otherwise
    /// fill memory with them.
    static let capacity = Int(SourceFormat.longestSeconds) * 50
    private static let checkpointShift = 5
    private static let checkpointMask = (1 << checkpointShift) - 1

    private(set) var entries: ContiguousArray<Entry> = []
    /// Only the variable part needs checkpoints. A lookup walks at most 31 entries after the binary search.
    private var checkpoints: [Int64] = []
    /// Leading packets with identical frame counts, giving O(1) seeks on Opus, AAC and fixed-block lossless
    private var uniformFrames: UInt16 = 0
    private var uniformCount = 0
    private var offsetsOrdered = true
    /// The codec frame the first packet starts on: 0, unless the list starts at a seek point.
    let firstFrame: Int64
    /// Codec frames in every packet listed.
    private(set) var frames: Int64 = 0

    init(firstFrame: Int64 = 0) {
        self.firstFrame = firstFrame
    }

    var count: Int { entries.count }
    subscript(index: Int) -> Entry { entries[index] }

    mutating func reserveCapacity(_ minimumCapacity: Int) {
        entries.reserveCapacity(min(max(minimumCapacity, 0), Self.capacity))
    }

    mutating func append(offset: Int64, size: Int, frames: Int) throws {
        let index = entries.count
        guard index < Self.capacity else { throw AudioFailure.damaged }
        guard let offset = UInt32(exactly: offset), let size = UInt16(exactly: size), size > 0,
              let frames = UInt16(exactly: frames) else { throw AudioFailure.unsupported }
        if let last = entries.last, offset < last.offset {
            offsetsOrdered = false
        }
        if index == 0 { uniformFrames = frames }
        if uniformCount == index, frames == uniformFrames, frames > 0 {
            uniformCount += 1
        } else if (index - uniformCount) & Self.checkpointMask == 0 {
            checkpoints.append(firstFrame + self.frames)
        }
        entries.append(Entry(offset: offset, size: size, frames: frames))
        self.frames += Int64(frames)
    }

    /// A run of adjacent MP4 samples of equal duration. Hold a single mutable access for the whole run.
    mutating func appendRun(count: Int, at start: Int64, frames: Int, size: (Int) throws -> Int) throws -> Int64 {
        guard count >= 0, count <= Self.capacity - entries.count else { throw AudioFailure.damaged }
        var offset = start
        for index in 0..<count {
            let bytes = try size(index)
            try append(offset: offset, size: bytes, frames: frames)
            offset += Int64(bytes)
        }
        return offset
    }

    /// For a container whose packets carry no size, as FLAC's frames, the last one's end moving until the next starts
    mutating func resizeLast(to size: Int) throws {
        guard let last = entries.last else { return }
        guard let size = UInt16(exactly: size), size > 0 else { throw AudioFailure.unsupported }
        entries[entries.count - 1] = Entry(offset: last.offset, size: size, frames: last.frames)
    }

    /// For a last packet found damaged, which a decoder never takes before the next is listed
    mutating func removeLast() {
        guard let last = entries.popLast() else { return }
        let index = entries.count
        frames -= Int64(last.frames)
        if uniformCount > index {
            uniformCount = index
        } else if (index - uniformCount) & Self.checkpointMask == 0 {
            checkpoints.removeLast()
        }
        if index == 0 {
            offsetsOrdered = true
        }
    }

    /// Nil past the packets listed so far.
    func packet(holding frame: Int64) -> (index: Int, start: Int64)? {
        // A waiting seek asks on every piece, so skip the walk past the list
        guard frame >= firstFrame, frame < firstFrame + frames else { return nil }
        if uniformCount > 0 {
            let step = Int64(uniformFrames)
            let uniformEnd = firstFrame + Int64(uniformCount) * step
            if frame < uniformEnd {
                let index = Int((frame - firstFrame) / step)
                return (index, firstFrame + Int64(index) * step)
            }
        }
        var (low, high) = (0, checkpoints.count)
        while low + 1 < high {
            let mid = (low + high) >> 1
            if checkpoints[mid] <= frame {
                low = mid
            } else {
                high = mid
            }
        }
        var start = checkpoints[low]
        for index in (uniformCount + (low << Self.checkpointShift))..<entries.count {
            let end = start + Int64(entries[index].frames)
            if frame < end {
                return (index, start)
            }
            start = end
        }
        return nil
    }

    func start(of index: Int) -> Int64 {
        let clamped = min(max(index, 0), entries.count)
        if clamped == entries.count { return firstFrame + frames }
        if clamped <= uniformCount {
            return firstFrame + Int64(clamped) * Int64(uniformFrames)
        }
        let block = (clamped - uniformCount) >> Self.checkpointShift
        var total = checkpoints[block]
        for i in (uniformCount + (block << Self.checkpointShift))..<clamped {
            total += Int64(entries[i].frames)
        }
        return total
    }

    func index(ofOffset offset: UInt32) -> Int? {
        guard offsetsOrdered else {
            return entries.firstIndex { $0.offset == offset }
        }
        var (low, high) = (0, entries.count)
        while low < high {
            let mid = (low + high) >> 1
            if entries[mid].offset < offset {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low < entries.count && entries[low].offset == offset ? low : nil
    }
}

enum PacketSources {
    static let sniffLength = 8

    static func make(sniffing head: UnsafeRawBufferPointer) throws(AudioFailure) -> any PacketSource {
        guard head.count >= sniffLength else { throw .damaged }
        if head.prefix(4).elementsEqual([0x1A, 0x45, 0xDF, 0xA3]) {
            return WebMDemuxer()
        }
        // Of what plays, only FLAC may lead with an ID3v2 tag
        if head.prefix(4).elementsEqual("fLaC".utf8) || head.prefix(3).elementsEqual("ID3".utf8) {
            return FLACDemuxer()
        }
        let box = head[4..<8]
        if box.elementsEqual("ftyp".utf8) || box.elementsEqual("styp".utf8) || box.elementsEqual("moov".utf8) {
            return MP4Demuxer()
        }
        throw .unsupported
    }
}
