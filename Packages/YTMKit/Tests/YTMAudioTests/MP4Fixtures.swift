import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

extension Fixtures {
    private struct M4AKey: Hashable, Sendable {
        let hash: ContentHash
        let rate: UInt64
        let format: AudioFormatID
    }

    private static let m4aCache = CoalescedCache<M4AKey, Data>()

    /// `samples` in both channels as AudioToolbox's own encoder writes AAC or HE-AAC in an `.m4a`, with Apple's gapless note
    static func m4a(_ samples: [Float], rate: Double = 44_100, format: AudioFormatID = kAudioFormatMPEG4AAC) throws -> Data {
        let key = M4AKey(hash: sampleHash(samples), rate: rate.bitPattern, format: format)
        return try m4aCache.value(for: key) {
            let stored = AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: format, mFormatFlags: 0, mBytesPerPacket: 0,
                mFramesPerPacket: format == kAudioFormatMPEG4AAC ? 1_024 : 2_048, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0
            )
            var levels: [Int32] = []
            levels.reserveCapacity(samples.count * 2)
            for sample in samples {
                let level = Int32((sample * 32_767).rounded()) << 16
                levels.append(level)
                levels.append(level)
            }
            return try written(levels, as: stored, in: kAudioFileM4AType)
        }
    }

    /// `samples` encoded as AAC in a plain file laid out as `layout` has it, Apple's gapless note giving their
    /// priming and length unless `noted` is false
    static func plainAAC(_ samples: [Float], noted: Bool = true, layout: MP4Writer.Layout = .init()) throws -> (file: Data, packets: [[UInt8]]) {
        let encoded = try encode(samples, format: kAudioFormatMPEG4AAC, rate: 44_100)
        var layout = layout
        if noted {
            layout.items.append(MP4Writer.gapless(
                priming: encoded.leadingFrames, frames: samples.count, padding: encoded.packets.count * 1_024 - encoded.leadingFrames - samples.count
            ))
        }
        let entry = MP4Writer.entry(Array(try #require(encoded.cookie)), rate: 44_100)
        return (MP4Writer.plain(encoded.packets, entry: entry, layout: layout), encoded.packets)
    }

    /// `data` in a file of `name`, gone once `body` returns
    static func onDisk<T>(_ data: Data, named name: String, _ body: (URL) throws -> T) throws -> T {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: name)
        try data.write(to: url)
        return try body(url)
    }
}

extension MP4Writer {
    /// How a plain file lays its packets out and what its movie holds besides
    struct Layout {
        /// Samples in each chunk, the last repeating
        var chunks = [3, 3, 2]
        /// Bytes between chunks, as a film's pictures lie between its sound's
        var gap = 0
        /// 64 bit chunk offsets
        var wide = false
        var moovLast = false
        /// A text track before the sound's
        var otherTrack = false
        /// One size given for every sample
        var uniform = false
        var lastDelta: UInt32?
        /// The media's ticks a second, each packet's 1,024 frames rounded down to whole ticks
        var scale = 44_100
        var edits: [UInt8] = []
        var items: [[UInt8]] = []
        /// QuickTime's meta has no version and flags
        var versionedMeta = true
        /// Items ahead of `items`, as `Data` so a multi-megabyte one is never copied as `[UInt8]`
        var itemData: [Data] = []
    }

    /// A sample entry around its cookie, AAC's in esds or with `type` alac ALAC's in alac
    static func entry(_ cookie: [UInt8], rate: UInt32, type: String = "mp4a") -> [UInt8] {
        box(type, [UInt8](repeating: 0, count: 6) + u16(1) + [UInt8](repeating: 0, count: 8) + u16(2) + u16(16) + [0, 0, 0, 0]
            + u32(rate << 16) + box(type == "mp4a" ? "esds" : type, [0, 0, 0, 0] + cookie))
    }

    /// ALACSpecificConfig with Apple's encoder's tuning
    static func alacConfig(frames: UInt32 = 4_096, bits: UInt8 = 16, channels: UInt8 = 2, rate: UInt32 = 44_100, compatible: UInt8 = 0) -> [UInt8] {
        u32(frames) + [compatible, bits, 40, 10, 14, channels] + u16(255) + u32(0) + u32(0) + u32(rate)
    }

    /// A track of `entry`, its sample tables after the description
    static func track(
        _ entry: [UInt8], tables: [UInt8] = [], scale: UInt32, duration: UInt32, edits: [UInt8] = [], handler: String = "soun"
    ) -> [UInt8] {
        let table = box("stbl", box("stsd", [0, 0, 0, 0] + u32(1) + entry) + tables)
        let media = box("mdia", box("mdhd", [0, 0, 0, 0] + u32(0) + u32(0) + u32(scale) + u32(duration) + [0, 0, 0, 0])
            + box("hdlr", [0, 0, 0, 0, 0, 0, 0, 0] + Array(handler.utf8) + [UInt8](repeating: 0, count: 13)) + box("minf", table))
        return box("trak", box("tkhd", [0, 0, 0, 3] + u32(0) + u32(0) + u32(1) + [UInt8](repeating: 0, count: 64)) + edits + media)
    }

    /// An edit list of one edit, its start in media ticks
    static func edit(length: UInt64, start: UInt64) -> [UInt8] {
        box("edts", box("elst", [1, 0, 0, 0] + u32(1) + u64(length) + u64(start) + u16(1) + u16(0)))
    }

    static func movie(scale: UInt32, _ children: [UInt8]) -> [UInt8] {
        box("moov", movieHeader(scale: scale) + children)
    }

    static func movieHeader(scale: UInt32) -> [UInt8] {
        box("mvhd", [0, 0, 0, 0] + u32(0) + u32(0) + u32(scale) + [UInt8](repeating: 0, count: 84))
    }

    /// `packets` of 1,024 frames at 44.1 kHz in a plain file
    static func plain(_ packets: [[UInt8]], entry: [UInt8], layout: Layout = .init()) -> Data {
        var counts: [Int] = []
        var listed = 0
        while listed < packets.count {
            counts.append(min(layout.chunks[min(counts.count, layout.chunks.count - 1)], packets.count - listed))
            listed += counts[counts.count - 1]
        }
        var media: [UInt8] = []
        var starts: [Int] = []
        starts.reserveCapacity(counts.count)
        var first = 0
        for count in counts {
            if layout.gap > 0 {
                media.append(contentsOf: repeatElement(0, count: layout.gap))
            }
            starts.append(media.count)
            for packet in packets[first..<first + count] {
                media.append(contentsOf: packet)
            }
            first += count
        }
        let runs = counts.indices.filter { $0 == 0 || counts[$0] != counts[$0 - 1] }
        let chunking = u32(UInt32(runs.count)) + runs.flatMap { u32(UInt32($0 + 1)) + u32(UInt32(counts[$0])) + u32(1) }
        let delta = UInt32(layout.scale * 1_024 / 44_100)
        let times = layout.lastDelta.map { u32(2) + u32(UInt32(packets.count - 1)) + u32(delta) + u32(1) + u32($0) }
            ?? u32(1) + u32(UInt32(packets.count)) + u32(delta)
        let sizes = layout.uniform ? u32(UInt32(packets[0].count)) + u32(UInt32(packets.count))
            : u32(0) + u32(UInt32(packets.count)) + packets.flatMap { u32(UInt32($0.count)) }
        let hasItems = !layout.items.isEmpty || !layout.itemData.isEmpty
        let hdlr = hasItems ? box("hdlr", [UInt8](repeating: 0, count: 8) + Array("mdirappl".utf8) + [UInt8](repeating: 0, count: 9)) : []
        let ilstBodyCount = layout.items.reduce(0) { $0 + $1.count } + layout.itemData.reduce(0) { $0 + $1.count }
        let ilstCount = 8 + ilstBodyCount
        let metaBodyCount = (layout.versionedMeta ? 4 : 0) + hdlr.count + ilstCount
        let metaCount = 8 + metaBodyCount
        let udtaCount = hasItems ? 8 + metaCount : 0
        let other = layout.otherTrack ? track(box("text", []), scale: 1_000, duration: 0, handler: "text") : []
        let mvhd = movieHeader(scale: 44_100)
        func sound(at base: Int) -> [UInt8] {
            var offsets: [UInt8] = []
            offsets.reserveCapacity(starts.count * (layout.wide ? 8 : 4))
            for start in starts {
                offsets.append(contentsOf: layout.wide ? u64(UInt64(base + start)) : u32(UInt32(base + start)))
            }
            let tables = box("stts", [0, 0, 0, 0] + times) + box("stsc", [0, 0, 0, 0] + chunking) + box("stsz", [0, 0, 0, 0] + sizes)
                + box(layout.wide ? "co64" : "stco", [0, 0, 0, 0] + u32(UInt32(starts.count)) + offsets)
            return track(entry, tables: tables, scale: UInt32(layout.scale), duration: UInt32(packets.count) * delta, edits: layout.edits)
        }
        let head = box("ftyp", Array("M4A ".utf8) + [0, 0, 0, 0] + Array("M4A mp42isom".utf8))
        let data = box("mdat", media)
        // Measure moov without materialising potentially multi-megabyte metadata boxes.
        let base = layout.moovLast ? head.count + 8 : head.count + 8 + mvhd.count + other.count + sound(at: 0).count + udtaCount + 8
        let trackBytes = sound(at: base)
        let moovBodyCount = mvhd.count + other.count + trackBytes.count + udtaCount
        var result = Data()
        result.reserveCapacity(head.count + 8 + moovBodyCount + data.count)
        result.append(contentsOf: head)
        if layout.moovLast {
            result.append(contentsOf: data)
        }
        result.append(contentsOf: u32(UInt32(moovBodyCount + 8)))
        result.append(contentsOf: "moov".utf8)
        result.append(contentsOf: mvhd)
        result.append(contentsOf: other)
        result.append(contentsOf: trackBytes)
        // Stream udta/meta/ilst headers and item payloads straight into `result` to avoid multi-megabyte copies.
        if hasItems {
            result.append(contentsOf: u32(UInt32(udtaCount)))
            result.append(contentsOf: "udta".utf8)
            result.append(contentsOf: u32(UInt32(metaCount)))
            result.append(contentsOf: "meta".utf8)
            if layout.versionedMeta {
                result.append(contentsOf: [0, 0, 0, 0])
            }
            result.append(contentsOf: hdlr)
            result.append(contentsOf: u32(UInt32(ilstCount)))
            result.append(contentsOf: "ilst".utf8)
            for item in layout.itemData {
                result.append(item)
            }
            for item in layout.items {
                result.append(contentsOf: item)
            }
        }
        if !layout.moovLast {
            result.append(contentsOf: data)
        }
        return result
    }

    /// An item of `value`, its type 1 UTF-8 text, 13 JPEG and 14 PNG
    static func item(_ code: UInt32, _ value: [UInt8], type: UInt32 = 1) -> [UInt8] {
        Array(itemData(code, value, type: type))
    }

    /// An item of `value` then `zeroPadding` zero bytes, as `Data` so a multi-megabyte one is never copied as `[UInt8]`
    static func itemData(_ code: UInt32, _ value: [UInt8], zeroPadding: Int = 0, type: UInt32 = 1) -> Data {
        let size = UInt32(value.count + zeroPadding + 16)
        var result = Data(capacity: Int(size) + 8)
        result.append(contentsOf: u32(size + 8) + u32(code) + u32(size) + Array("data".utf8) + u32(type) + u32(0) + value)
        // Growing `count` fills with zeros
        result.count += zeroPadding
        return result
    }

    /// A freeform item, as taggers write ReplayGain
    static func freeform(_ name: String, _ value: String) -> [UInt8] {
        box("----", box("mean", [0, 0, 0, 0] + Array("com.apple.iTunes".utf8)) + box("name", [0, 0, 0, 0] + Array(name.utf8))
            + box("data", u32(1) + u32(0) + Array(value.utf8)))
    }

    /// Apple's gapless note
    static func gapless(priming: Int, frames: Int, padding: Int) -> [UInt8] {
        freeform("iTunSMPB", " 00000000 " + String(format: "%08X %08X %016llX", priming, padding, frames) + " 00000000 00000000")
    }
}
