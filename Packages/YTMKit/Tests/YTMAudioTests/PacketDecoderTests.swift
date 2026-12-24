import AudioToolbox
import Foundation
import Testing
@testable import YTMAudio

struct DecodableFile {
    let source: any PacketSource
    let file: FileHandle
    let state: PacketDecoder.SourceState

    /// `data` parsed in one call and written to `scratch`, which the caller reuses, else to a temporary file
    init(_ data: Data, at scratch: URL? = nil) throws {
        let url = scratch ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try data.write(to: url)
        file = try FileHandle(forReadingFrom: url)
        if scratch == nil {
            try FileManager.default.removeItem(at: url)
        }
        let source = try data.withUnsafeBytes { try PacketSources.make(sniffing: $0) }
        try data.withUnsafeBytes { try source.parse($0) }
        self.source = source
        state = PacketDecoder.SourceState(
            packets: source.packets, available: Int64(data.count), complete: true, trailingFrames: source.trailingFrames
        )
    }

    /// The left channel from `frame` on, up to `limit` frames, from `packets` in place of the whole file's
    func decode(from frame: Int64 = 0, limit: Int = .max, packets: PacketIndex? = nil) throws -> [Float] {
        let decoder = try PacketDecoder(source: try #require(source.format), file: file)
        decoder.seek(to: frame)
        let state = packets.map {
            PacketDecoder.SourceState(packets: $0, available: self.state.available, complete: false, trailingFrames: 0)
        } ?? self.state
        var out: [Float] = []
        while out.count < limit, case .frames(let count) = try decoder.supply(state) {
            let taken = min(count, limit - out.count)
            out += UnsafeBufferPointer(start: decoder.samples(0), count: taken)
            decoder.consume(taken)
        }
        return out
    }
}

/// The shift of `signal` against `reference` that matches best, within `search` frames.
func bestLag(_ signal: ArraySlice<Float>, in reference: [Float], at start: Int, search: Int = 200) -> Int {
    signal.withUnsafeBufferPointer { sig in
        reference.withUnsafeBufferPointer { ref in
            let count = sig.count
            let refCount = ref.count
            guard let sigBase = sig.baseAddress, let refBase = ref.baseAddress else { return -search }
            var best = -search
            var bestScore = Float.infinity
            // Sums in index order, 1 for each frame outside `reference`; a partial sum only grows, so stopping at the best is safe
            for lag in -search...search {
                let offset = start + lag
                let lo = min(max(0, -offset), count)
                let hi = max(lo, min(count, refCount - offset))
                var total = Float(lo)
                var i = lo
                while i < hi && total < bestScore {
                    total += abs(sigBase[i] - refBase[offset + i])
                    i += 1
                }
                while i < count && total < bestScore {
                    total += 1
                    i += 1
                }
                if total < bestScore {
                    bestScore = total
                    best = lag
                }
            }
            return best
        }
    }
}

struct PacketDecoderTests {
    @Test func finalTrimmedBlockDrainsWithoutAnotherReadAndCanSeekAgain() throws {
        let song = try DecodableFile(Fixtures.aacMP4(Fixtures.signal(frames: 4_096), edited: true))
        let decoder = try PacketDecoder(source: try #require(song.source.format), file: song.file)
        var reads = 0
        func state() -> PacketDecoder.SourceState {
            reads += 1
            return song.state
        }
        try #require(try decoder.supply(state()) == .frames(4_096))
        decoder.consume(4_095)
        try #require(try decoder.supply(state()) == .frames(1))
        decoder.consume(1)
        #expect(try decoder.supply(state()) == .ended)
        #expect(reads == 1 && decoder.position == 4_096)
        decoder.seek(to: .max)
        #expect(try decoder.supply(song.state) == .ended)
        decoder.seek(to: 4_095)
        #expect(try decoder.supply(song.state) == .frames(1))
    }

    @Test func positionedReadsAreBoundedAndLeaveTheFilePositionAlone() throws {
        try Fixtures.onDisk(Data([1, 2, 3, 4]), named: "packet") { url in
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            try file.seek(toOffset: 3)
            #expect(file.readBytes(at: 1, count: 2) == Data([2, 3]))
            #expect(file.readBytes(at: 1, count: 4) == nil)
            #expect(file.readBytes(at: .max, count: 1) == nil)
            #expect(file.readBytes(at: 4, count: 0) == Data())
            var scratch = [UInt8](repeating: 0, count: 2)
            scratch.withUnsafeMutableBytes { buffer in
                #expect(!file.readBytes(at: 0, count: 3, into: buffer))
                #expect(!file.readBytes(at: -1, count: 2, into: buffer))
                #expect(file.readBytes(at: 2, count: 2, into: buffer))
            }
            #expect(scratch == [3, 4])
            #expect(try file.offset() == 3)
        }
    }

    @Test func partlyUsedAudioNeedsNoNewPacketIndex() throws {
        let song = try DecodableFile(Fixtures.opusWebM(Fixtures.signal(frames: 48_000)))
        let decoder = try PacketDecoder(source: try #require(song.source.format), file: song.file)
        var reads = 0
        func read() -> PacketDecoder.SourceState {
            reads += 1
            return song.state
        }
        guard case .frames(let count) = try decoder.supply(read()), count > 1 else {
            Issue.record("no audio to split")
            return
        }
        decoder.consume(1)
        let rest = try decoder.supply(read())
        #expect(rest == .frames(count - 1))
        #expect(reads == 1)
        decoder.consume(count - 1)
        _ = try decoder.supply(read())
        #expect(reads == 2)
    }

    /// AudioToolbox's Opus decoder runs `opusDecoderDelay` ahead of libopus:
    /// decoding its own encoder's Opus, the sound must start where it did.
    @Test func cutsOpusToTheExactLengthAndPlace() throws {
        let samples = Fixtures.signal(frames: 48_000, silence: 1_000)
        let decoded = try DecodableFile(Fixtures.opusWebM(samples)).decode()
        #expect(decoded.count == samples.count)
        #expect(decoded.firstIndex { abs($0) > 0.05 } == 1_000)
        // A lossy codec may shift the tone's phase by a few frames, no more.
        #expect(abs(bestLag(samples[2_000..<3_000], in: decoded, at: 2_000)) <= 4)
    }

    @Test func cutsAACToTheExactLengthAndPlace() throws {
        let samples = Fixtures.signal(frames: 44_100, silence: 1_000)
        let encoded = try Fixtures.encode(samples, format: kAudioFormatMPEG4AAC, rate: 44_100)
        #expect(encoded.leadingFrames == Int(MP4Demuxer.defaultPriming))
        let edited = try DecodableFile(Fixtures.aacMP4(samples, edited: true)).decode()
        #expect(edited.count == samples.count, "the edit list gives the length")
        #expect(bestLag(samples[2_000..<3_000], in: edited, at: 2_000) == 0)
        // Without one, as YouTube's, only the priming is known to cut.
        let plain = try DecodableFile(Fixtures.aacMP4(samples)).decode()
        #expect(plain.count == encoded.packets.count * 1_024 - encoded.leadingFrames)
        #expect(bestLag(samples[2_000..<3_000], in: plain, at: 2_000) == 0)
    }

    @Test func seeksToTheExactFrame() throws {
        for data in [try Fixtures.opusWebM(Fixtures.signal(frames: 96_000)), try Fixtures.aacMP4(Fixtures.signal(frames: 96_000))] {
            let file = try DecodableFile(data)
            let whole = try file.decode()
            for target in [0, 1, 12_345, 60_000] {
                let part = try file.decode(from: Int64(target), limit: 3_000)
                #expect(part.count == 3_000)
                #expect(bestLag(part[..<1_000], in: whole, at: target) == 0, "seek to \(target)")
                // AAC is exact after its pre-roll; Opus settles within its 80 ms.
                #expect(largestError(part, whole[target...]) < (file.source.format?.isOpus == true ? 0.05 : 1e-5))
            }
        }
    }

    @Test func reusesOneDecoderAcrossRepeatedSeeksForEveryCodec() throws {
        let samples = Fixtures.signal(frames: 96_000)
        let files: [(name: String, data: Data, tolerance: Float)] = [
            ("opus", try Fixtures.opusWebM(samples), 0.05),
            ("aac", try Fixtures.aacMP4(samples), 1e-5),
            ("flac", try Fixtures.lossless(frames: 96_000, bits: 16, rate: 44_100, format: kAudioFormatFLAC).file, 1e-6),
            ("alac", try Fixtures.lossless(frames: 96_000, bits: 16, rate: 44_100, format: kAudioFormatAppleLossless).file, 1e-6),
        ]
        for (name, data, tolerance) in files {
            let file = try DecodableFile(data)
            let whole = try file.decode()
            let decoder = try PacketDecoder(source: try #require(file.source.format), file: file.file)
            for target in [48_000, 12_345, 0, 60_000] {
                decoder.seek(to: Int64(target))
                var out: [Float] = []
                while out.count < 3_000, case .frames(let count) = try decoder.supply(file.state) {
                    let taken = min(count, 3_000 - out.count)
                    out += UnsafeBufferPointer(start: decoder.samples(0), count: taken)
                    decoder.consume(taken)
                }
                #expect(out.count == 3_000, "\(name) at \(target)")
                #expect(bestLag(out[..<1_000], in: whole, at: target) == 0, "\(name) lag at \(target)")
                #expect(largestError(out, whole[target...]) < tolerance, "\(name) error at \(target)")
            }
        }
    }

    private func decode(_ file: DecodableFile, listing packets: [(offset: Int64, size: Int)]) throws -> (frames: Int, then: PacketDecoder.Supply) {
        var state = file.state
        state.packets = PacketIndex()
        for packet in packets {
            try state.packets.append(offset: packet.offset, size: packet.size, frames: 960)
        }
        let decoder = try PacketDecoder(source: try #require(file.source.format), file: file.file)
        var frames = 0
        while true {
            let supply = try decoder.supply(state)
            guard case .frames(let count) = supply else { return (frames, supply) }
            frames += count
            decoder.consume(count)
        }
    }

    @Test func decodesPacketsListedOutOfOrderOneAtATime() throws {
        let file = try DecodableFile(Fixtures.opusWebM(Fixtures.signal(frames: 48_000)))
        let (earlier, later) = (file.source.packets[4], file.source.packets[5])
        // The second ends a byte before the first starts, so one read of both would span -1 bytes.
        let (frames, then) = try decode(file, listing: [
            (Int64(later.offset), Int(later.size)),
            (Int64(earlier.offset), Int(later.offset - earlier.offset) - 1),
        ])
        #expect(frames > 0 && then == .ended)
    }

    @Test func endsAtAPacketPastTheEndOfACompleteFile() throws {
        let file = try DecodableFile(Fixtures.opusWebM(Fixtures.signal(frames: 48_000)))
        let first = file.source.packets[0]
        let (frames, then) = try decode(file, listing: [
            (Int64(first.offset), Int(first.size)), (file.state.available + 10, 100), (Int64(first.offset), Int(first.size)),
        ])
        #expect(frames < 960 && then == .ended, "the packet before it, less the pre-skip, rather than waiting for ever")
    }

    @Test func waitsForBytesNotYetDownloaded() throws {
        let data = try Fixtures.opusWebM(Fixtures.signal(frames: 48_000))
        let file = try DecodableFile(data)
        let decoder = try PacketDecoder(source: try #require(file.source.format), file: file.file)
        var partial = file.state
        partial.available = Int64(file.source.packets[30].offset)
        partial.complete = false
        var frames = 0
        while case .frames(let count) = try decoder.supply(partial) {
            frames += count
            decoder.consume(count)
        }
        #expect(try decoder.supply(partial) == .waiting)
        // The 30 packets the bytes reach, less the pre-skip, part cut and part held back by the decoder.
        #expect(frames == 30 * 960 - 312)
        while case .frames(let count) = try decoder.supply(file.state) {
            frames += count
            decoder.consume(count)
        }
        #expect(frames == 48_000)
        #expect(try decoder.supply(file.state) == .ended)
    }

    /// A seek run's next packet missing from the whole file's list, as a damaged index gives, starts again
    /// where the run had got to.
    @Test func followsAListWithoutTheRunsPacketFromWhereItGotTo() throws {
        let data = try Fixtures.opusWebM(Fixtures.signal(frames: 144_000), cues: true)
        let file = try DecodableFile(data)
        // The Cluster at one second, as the last holds only the final packet.
        let point = try #require(file.source.seekPoints.dropFirst().first)
        let run = file.source.resumed(at: point)
        try data.withUnsafeBytes { try run.parse(UnsafeRawBufferPointer(rebasing: $0[Int(point.offset)...])) }
        let decoder = try PacketDecoder(source: try #require(file.source.format), file: file.file)
        decoder.seek(to: point.frame + 4_800)
        var partial = file.state
        partial.packets = run.packets
        partial.complete = false
        if case .frames(let count) = try decoder.supply(partial) {
            decoder.consume(count)
        }
        let reached = decoder.position
        #expect(reached > point.frame + 4_800)
        decoder.follow(PacketIndex(), from: run.packets)
        var out: [Float] = []
        while case .frames(let count) = try decoder.supply(file.state) {
            out += UnsafeBufferPointer(start: decoder.samples(0), count: count)
            decoder.consume(count)
        }
        let whole = try file.decode(from: reached)
        #expect(out.count == whole.count && reached + Int64(out.count) == 144_000, "to the exact end")
        #expect(largestError(out, whole) < 1e-6)
    }

    @Test func warmsOpusDecoderCleanly() throws {
        PacketDecoder.warmOpus()
        PacketDecoder.warmOpus()
        let samples = Fixtures.signal(frames: 4_800)
        let decoded = try DecodableFile(Fixtures.opusWebM(samples)).decode()
        #expect(decoded.count == samples.count)
    }

    @Test func resumedSourceLengthAndTrailingFramesIncludeFirstFrame() throws {
        // Edited MP4 resumed at the second fragment keeps exact trailingFrames and plays to the real end
        let aacSamples = Fixtures.signal(frames: 95_500)
        let mp4 = try Fixtures.aacMP4(aacSamples, rate: Fixtures.rate, edited: true, indexed: true)
        let mp4File = try DecodableFile(mp4)
        #expect(mp4File.source.trailingFrames > 0, "fixture has non-zero trailing padding to trim")
        let half = mp4File.source.packets.count / 2
        let mp4Point = try #require(mp4File.source.seekPoints.dropFirst().first)
        let exactFrame = mp4File.source.packets.start(of: half)
        let resumedMP4 = mp4File.source.resumed(at: SeekPoint(frame: exactFrame, offset: mp4Point.offset))
        try mp4.withUnsafeBytes { try resumedMP4.parse(UnsafeRawBufferPointer(rebasing: $0[Int(mp4Point.offset)...])) }
        #expect(resumedMP4.trailingFrames == mp4File.source.trailingFrames)
        let mp4Decoder = try PacketDecoder(source: try #require(mp4File.source.format), file: mp4File.file)
        let mp4State = PacketDecoder.SourceState(
            packets: resumedMP4.packets, available: Int64(mp4.count), complete: true, trailingFrames: resumedMP4.trailingFrames
        )
        #expect(mp4Decoder.length(of: mp4State) == Int64(aacSamples.count))
        let mp4Start = exactFrame + 4_096
        mp4Decoder.seek(to: mp4Start)
        var mp4Out: [Float] = []
        while case .frames(let count) = try mp4Decoder.supply(mp4State) {
            mp4Out += UnsafeBufferPointer(start: mp4Decoder.samples(0), count: count)
            mp4Decoder.consume(count)
        }
        let mp4Whole = try mp4File.decode(from: mp4Start)
        #expect(mp4Out.count == mp4Whole.count && mp4Start + Int64(mp4Out.count) == Int64(aacSamples.count))
        #expect(largestError(mp4Out, mp4Whole) < 1e-5)

        // Opus WebM resumed past halfway plays to EOF rather than truncating at the seek run's frame count
        let opusSamples = Fixtures.signal(frames: 192_000)
        let webm = try Fixtures.opusWebM(opusSamples, cues: true)
        let webmFile = try DecodableFile(webm)
        let webmPoint = try #require(webmFile.source.seekPoints.dropLast().last)
        #expect(webmPoint.frame > Int64(opusSamples.count / 2))
        let resumedWebM = webmFile.source.resumed(at: webmPoint)
        try webm.withUnsafeBytes { try resumedWebM.parse(UnsafeRawBufferPointer(rebasing: $0[Int(webmPoint.offset)...])) }
        let webmDecoder = try PacketDecoder(source: try #require(webmFile.source.format), file: webmFile.file)
        let webmState = PacketDecoder.SourceState(
            packets: resumedWebM.packets, available: Int64(webm.count), complete: true, trailingFrames: resumedWebM.trailingFrames
        )
        let expectedWebMLength = try #require(webmDecoder.length(of: webmState))
        // Cues are 1 ms (48 frames) late in Fixtures.opusWebM
        #expect(expectedWebMLength == Int64(opusSamples.count) + 48)
        let webmStart = webmPoint.frame + 4_800
        webmDecoder.seek(to: webmStart)
        var webmOut: [Float] = []
        while case .frames(let count) = try webmDecoder.supply(webmState) {
            webmOut += UnsafeBufferPointer(start: webmDecoder.samples(0), count: count)
            webmDecoder.consume(count)
        }
        #expect(webmStart + Int64(webmOut.count) == expectedWebMLength && !webmOut.isEmpty)
    }
}
