import Foundation

/// A plain file, its packets listed in its movie rather than in fragments
extension MP4Demuxer {
    /// Walks the sample tables of ISO 14496-12 8.6.1.2 and 8.7 together in one pass, each packet's frames counted from
    /// the time so far, so a timescale other than the rate never drifts
    static func samples(in table: UnsafeRawBufferPointer, scale: UInt64, rate: Double) throws -> PacketIndex {
        guard let times = try MP4.child([MP4.stts], in: table), let runs = try MP4.child([MP4.stsc], in: table),
              let sizes = try MP4.child([MP4.stsz], in: table) else { throw AudioFailure.unsupported }
        let wide = try MP4.child([MP4.co64], in: table)
        guard let offsets = try wide ?? MP4.child([MP4.stco], in: table) else { throw AudioFailure.unsupported }
        var time = ByteReader(times), run = ByteReader(runs), chunk = ByteReader(offsets), size = ByteReader(sizes)
        try time.skip(4)
        var timeRuns = try time.uint(4)
        try run.skip(4)
        var runsLeft = try run.uint(4)
        try chunk.skip(4)
        let chunks = try chunk.uint(4)
        try size.skip(4)
        let uniform = try size.uint(4)
        let count = try size.uint(4)
        // A uniform size lists any count in a few bytes
        guard count <= PacketIndex.capacity else { throw AudioFailure.damaged }

        func nextRun() throws -> (first: UInt64, samples: UInt64)? {
            guard runsLeft > 0 else { return nil }
            runsLeft -= 1
            let first = try run.uint(4)
            let samples = try run.uint(4)
            // Another sample description is another codec
            guard try run.uint(4) == 1 else { throw AudioFailure.unsupported }
            guard samples > 0 else { throw AudioFailure.damaged }
            return (first, samples)
        }

        var packets = PacketIndex()
        let planned = uniform > 0 ? count : min(count, UInt64(size.remaining / 4))
        packets.reserveCapacity(Int(planned))
        var next = try nextRun()
        guard next?.first == 1 else { throw AudioFailure.damaged }
        var perChunk: UInt64 = 0
        var (left, delta, ticks, counted): (UInt64, UInt64, UInt64, Int64) = (0, 0, 0, 0)
        for index in 0..<chunks {
            if let current = next, current.first == index + 1 {
                perChunk = current.samples
                next = try nextRun()
                guard next.map({ $0.first > current.first }) ?? true else { throw AudioFailure.damaged }
            }
            var offset = Int64(clamping: try chunk.uint(wide == nil ? 4 : 8))
            for _ in 0..<perChunk {
                guard packets.count < count else { throw AudioFailure.damaged }
                let bytes = uniform > 0 ? uniform : try size.uint(4)
                while left == 0 {
                    guard timeRuns > 0 else { throw AudioFailure.damaged }
                    timeRuns -= 1
                    left = try time.uint(4)
                    delta = try time.uint(4)
                }
                left -= 1
                ticks += delta
                let end = try frames(ticks, scale: scale, rate: rate)
                // A packet of no frames would put every later one out of place
                guard end > counted else { throw AudioFailure.damaged }
                try packets.append(offset: offset, size: Int(bytes), frames: Int(end - counted))
                counted = end
                offset += Int64(bytes)
            }
        }
        guard packets.count == count, left == 0, timeRuns == 0 else { throw AudioFailure.damaged }
        return packets
    }

    /// Apple's gapless note, whose hex fields after the first are the priming, the padding and the music's frames
    static func gapless(in movie: UnsafeRawBufferPointer, rate: Double) -> (priming: Int64, frames: Int64)? {
        var note: String?
        try? MP4.forEachItem(in: movie) { type, item in
            if note == nil, type == MP4.freeform, try MP4.freeformName(of: item)?.elementsEqual("iTunSMPB".utf8) == true {
                note = try MP4.text(of: item)
            }
        }
        let fields = note?.split(separator: " ").prefix(4).map { UInt64($0, radix: 16) } ?? []
        let limit = UInt64(rate * SourceFormat.longestSeconds)
        guard fields.count == 4, let priming = fields[1], let frames = fields[3], frames > 0, priming <= limit, frames <= limit
        else { return nil }
        return (Int64(priming), Int64(frames))
    }
}
