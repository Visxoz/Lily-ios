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
        let chunks = Int(try chunk.uint(4))
        let offsetWidth = wide == nil ? 4 : 8
        try size.skip(4)
        let uniform = Int(try size.uint(4))
        let count = Int(try size.uint(4))
        // Check all declared table lengths before reserving the packet index.
        guard count <= PacketIndex.capacity, uniform > 0 || count <= size.remaining / 4,
              chunks <= chunk.remaining / offsetWidth, runsLeft <= run.remaining / 12,
              timeRuns <= time.remaining / 8 else { throw AudioFailure.damaged }

        func nextRun() throws -> (first: Int, samples: Int)? {
            guard runsLeft > 0 else { return nil }
            runsLeft -= 1
            let first = Int(try run.uint(4))
            let samples = Int(try run.uint(4))
            // Another sample description is another codec
            guard try run.uint(4) == 1 else { throw AudioFailure.unsupported }
            guard samples > 0 else { throw AudioFailure.damaged }
            return (first, samples)
        }

        func nextSize() throws -> Int {
            uniform > 0 ? uniform : Int(try size.uint(4))
        }

        var next = try nextRun()
        guard next?.first == 1 else { throw AudioFailure.damaged }
        var packets = PacketIndex()
        packets.reserveCapacity(count)
        let native = Double(scale) == rate
        let longest = rate * SourceFormat.longestSeconds
        var perChunk = 0
        var left = 0
        var delta: UInt64 = 0
        var ticks: UInt64 = 0
        for index in 0..<chunks {
            if let current = next, current.first == index + 1 {
                perChunk = current.samples
                next = try nextRun()
                guard next.map({ $0.first > current.first }) ?? true else { throw AudioFailure.damaged }
            }
            guard perChunk <= count - packets.count else { throw AudioFailure.damaged }
            var offset = Int64(clamping: try chunk.uint(offsetWidth))
            var remaining = perChunk
            while remaining > 0 {
                while left == 0 {
                    guard timeRuns > 0 else { throw AudioFailure.damaged }
                    timeRuns -= 1
                    left = Int(try time.uint(4))
                    delta = try time.uint(4)
                }
                let batch = min(remaining, left)
                if native {
                    // One tick is exactly one frame. Validate the duration once per run within this chunk.
                    guard delta > 0, Double(packets.frames + Int64(batch) * Int64(delta)) <= longest else { throw AudioFailure.damaged }
                    offset = try packets.appendRun(count: batch, at: offset, frames: Int(delta)) { _ in try nextSize() }
                } else {
                    for _ in 0..<batch {
                        ticks += delta
                        let end = try frames(ticks, scale: scale, rate: rate)
                        guard end > packets.frames else { throw AudioFailure.damaged }
                        let bytes = try nextSize()
                        try packets.append(offset: offset, size: bytes, frames: Int(end - packets.frames))
                        offset += Int64(bytes)
                    }
                }
                remaining -= batch
                left -= batch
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
