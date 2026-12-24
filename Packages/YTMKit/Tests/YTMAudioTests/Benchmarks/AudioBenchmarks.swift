import AVFoundation
import Foundation
import Testing
@testable import YTMAudio

/// Deterministic audio timing helper, 1-iteration smoke pass unless `YTM_BENCH=1`
enum AudioBench {
    static let full = ProcessInfo.processInfo.environment["YTM_BENCH"] == "1"
    static let blockFrames = 512
    static let rate = 48_000.0
    static let blockBudgetUs = Double(blockFrames) / rate * 1_000_000

    @inline(never)
    static func sink(_ value: Float) -> Float {
        value
    }

    @discardableResult
    static func run(
        _ name: String, warmup: Int = 5, samples: Int = 25, batch: Int = 64,
        realtimeBlock: Bool = true, _ body: () throws -> Float
    ) rethrows -> Double {
        let warmups = full ? warmup : 0
        let rounds = full ? samples : 1
        let inner = full ? batch : 1
        var acc: Float = 0
        for _ in 0..<warmups {
            for _ in 0..<inner { acc += try body() }
        }
        var timings: [Double] = []
        timings.reserveCapacity(rounds)
        let clock = ContinuousClock()
        for _ in 0..<rounds {
            let started = clock.now
            for _ in 0..<inner { acc += try body() }
            let elapsed = started.duration(to: clock.now)
            let parts = elapsed.components
            let us = Double(parts.seconds) * 1_000_000 + Double(parts.attoseconds) / 1_000_000_000_000
            timings.append(us / Double(inner))
        }
        let sorted = timings.sorted()
        let median = sorted[sorted.count / 2]
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
        let lowest = sorted[0]
        let chk = sink(acc)
        if full {
            if realtimeBlock {
                let xrt = median > 0 ? blockBudgetUs / median : 0
                print(
                    String(
                        format: "[BENCH] YTMAudio/%@ | n=%dx%d | median=%.2f us/blk | p95=%.2f us | min=%.2f us | headroom=%.0fxRT | chk=%.3f",
                        name, rounds, inner, median, p95, lowest, xrt, chk
                    )
                )
            } else {
                let rate = median > 0 ? 1_000_000 / median : 0
                print(
                    String(
                        format: "[BENCH] YTMAudio/%@ | n=%dx%d | median=%.2f us | p95=%.2f us | min=%.2f us | rate=%.1f op/s | chk=%.3f",
                        name, rounds, inner, median, p95, lowest, rate, chk
                    )
                )
            }
        }
        return median
    }

    static func signal(frames: Int, amplitude: Float) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let t = Double(i) / rate
            left[i] = amplitude * Float(sin(2 * .pi * 220 * t) * 0.6 + sin(2 * .pi * 3_520 * t) * 0.4)
            right[i] = amplitude * Float(sin(2 * .pi * 330 * t) * 0.6 + cos(2 * .pi * 4_400 * t) * 0.4)
        }
        return (left, right)
    }
}

@Suite(.serialized) struct AudioBenchmarks {
    @Test func dspSoundUnitActiveAndBypass512() throws {
        let frames = AudioBench.blockFrames
        let activeUnit = try makeSoundUnit(frames: frames) { pending in
            pending.equaliser = EqualiserBands.clamped([4, 3, 2, 0, -2, -1, 1, 3, 4, 4])
            pending.crossfeed = 0.25
            pending.widen = true
            pending.balance = 0.15
        }
        let bypassUnit = try makeSoundUnit(frames: frames) { _ in }
        let loud = AudioBench.signal(frames: frames, amplitude: 1.4)
        let quiet = AudioBench.signal(frames: frames, amplitude: 0.4)
        let activeUs = renderBench("dsp_soundunit_active_512", unit: activeUnit, input: loud)
        let bypassUs = renderBench("dsp_soundunit_bypass_512", unit: bypassUnit, input: quiet)
        #expect(activeUs >= 0 && bypassUs >= 0)
    }

    @Test func dspLimiterPeaksAndQuiet512() {
        let frames = AudioBench.blockFrames
        var peakLimiter = Limiter()
        peakLimiter.prepare(rate: AudioBench.rate)
        defer { peakLimiter.deallocate() }
        let loud = AudioBench.signal(frames: frames, amplitude: 2.0)
        var workL = loud.left
        var workR = loud.right
        let peakUs = AudioBench.run("dsp_limiter_peaks_512", batch: 128) {
            workL = loud.left
            workR = loud.right
            Fixtures.stereo(&workL, &workR) { peakLimiter.process($0, $1) }
            return workL[frames - 1]
        }

        var quietLimiter = Limiter()
        quietLimiter.prepare(rate: AudioBench.rate)
        defer { quietLimiter.deallocate() }
        let quiet = AudioBench.signal(frames: frames, amplitude: 0.4)
        // Warm past lookahead so fast-path delay runs
        for _ in 0..<2 {
            workL = quiet.left
            workR = quiet.right
            Fixtures.stereo(&workL, &workR) { quietLimiter.process($0, $1) }
        }
        let quietUs = AudioBench.run("dsp_limiter_quiet_512", batch: 256) {
            workL = quiet.left
            workR = quiet.right
            Fixtures.stereo(&workL, &workR) { quietLimiter.process($0, $1) }
            return workL[frames - 1]
        }
        #expect(peakUs >= 0 && quietUs >= 0)
    }

    @Test func dspStereoActiveBalanceAndRamping512() {
        let frames = AudioBench.blockFrames
        let source = AudioBench.signal(frames: frames, amplitude: 0.5)
        var workL = source.left
        var workR = source.right

        var fullStereo = Stereo()
        fullStereo.crossfeed = 0.3
        fullStereo.widen = true
        fullStereo.balance = 0.2
        // Settle past the 50 ms ramp
        for _ in 0..<8 {
            Fixtures.stereo(&workL, &workR) { fullStereo.process($0, $1, rate: AudioBench.rate) }
        }
        let activeUs = AudioBench.run("dsp_stereo_active_512", batch: 256) {
            workL = source.left
            workR = source.right
            Fixtures.stereo(&workL, &workR) { fullStereo.process($0, $1, rate: AudioBench.rate) }
            return workL[frames - 1] + workR[frames - 1]
        }

        var balanceStereo = Stereo()
        balanceStereo.balance = 0.25
        for _ in 0..<8 {
            Fixtures.stereo(&workL, &workR) { balanceStereo.process($0, $1, rate: AudioBench.rate) }
        }
        let balanceUs = AudioBench.run("dsp_stereo_balance_only_512", batch: 256) {
            workL = source.left
            workR = source.right
            Fixtures.stereo(&workL, &workR) { balanceStereo.process($0, $1, rate: AudioBench.rate) }
            return workL[frames - 1] + workR[frames - 1]
        }

        var rampStereo = Stereo()
        var toggle = false
        let rampUs = AudioBench.run("dsp_stereo_ramping_512", batch: 128) {
            toggle.toggle()
            rampStereo.crossfeed = toggle ? 0.3 : 0.1
            rampStereo.balance = toggle ? 0.2 : -0.2
            workL = source.left
            workR = source.right
            Fixtures.stereo(&workL, &workR) { rampStereo.process($0, $1, rate: AudioBench.rate) }
            return workL[frames - 1]
        }
        #expect(activeUs >= 0 && balanceUs >= 0 && rampUs >= 0)
    }

    @Test func dspBeatMel30s() throws {
        // 30 s in full mode, 1 s in smoke mode so routine `swift test` stays instant
        let seconds = AudioBench.full ? 30.0 : 1.0
        let total = Int(seconds * AudioBench.rate)
        let mono = (0..<total).map { Float(0.4 * sin(Double($0) * 0.03) + 0.2 * sin(Double($0) * 0.17)) }
        let us = AudioBench.run("dsp_beatmel_30s", warmup: 1, samples: 5, batch: 1, realtimeBlock: false) {
            guard let mel = BeatMel(rate: AudioBench.rate, seconds: seconds) else { return 0 }
            Fixtures.feed(mono, piece: 4_096) { mel.add(mono: $0, count: $1) }
            mel.finish()
            return Float(mel.frames) + (mel.mel.last ?? 0)
        }
        #expect(us >= 0)
    }

    @Test func loaderHeldBlocksCoalesce() {
        let total: Int64 = 64 << 20
        let chunk: Int64 = 64 << 10
        let us = AudioBench.run("loader_heldblocks_coalesce", warmup: 3, samples: 25, batch: 20, realtimeBlock: false) {
            var held = HeldBlocks(total: total)
            var sum: Int64 = 0
            // Fill leading contiguous blocks plus interleaved blocks to exercise both write coalescing and O(1) runEnd(from: 0)
            for block in 0..<16 {
                let base = Int64(block) * HeldBlocks.length
                for part in 0..<16 {
                    held.put(at: base + Int64(part) * chunk, count: chunk)
                    sum &+= held.runEnd(from: 0)
                }
            }
            for block in stride(from: 16, to: 64, by: 2) {
                let base = Int64(block) * HeldBlocks.length
                for part in 0..<16 {
                    held.put(at: base + Int64(part) * chunk, count: chunk)
                }
                sum &+= held.runEnd(from: base)
                sum &+= held.nextRange(readingAt: base) ?? 0
            }
            return Float((sum >> 16) & 0xFFFF)
        }
        #expect(us >= 0)
    }

    @Test func loaderLongStreamSeek() {
        // Six hours at 256 kbps, starting 90 minutes in with a 64 KiB delivery size
        let total: Int64 = 691_200_000
        let seek: Int64 = 172_800_000
        let block = HeldBlocks.length
        var complete: Int64 = 0
        AudioBench.run("loader_long_stream_seek", warmup: 3, samples: 21, batch: 3, realtimeBlock: false) {
            var held = HeldBlocks(total: total)
            var sum: Int64 = 0
            while let start = held.nextRange(readingAt: seek) {
                let end = min(total, (start / block + 1) * block)
                if end < total {
                    sum &+= held.nextRange(readingAt: seek, afterFilling: start..<end) ?? 0
                }
                var at = start
                while at < end {
                    let received = min(65_536, end - at)
                    held.put(at: at, count: received)
                    at += received
                    sum &+= held.runEnd(from: 0)
                    if start > 0 {
                        sum &+= held.runEnd(from: seek)
                        if seek / block != start / block, at < end {
                            sum &+= held.nextRange(readingAt: seek) ?? 0
                        }
                    }
                }
            }
            complete = held.runEnd(from: 0)
            return Float(sum)
        }
        #expect(complete == total)
    }

    private func makeSoundUnit(frames: Int, configure: (inout SoundUnit.Pending) -> Void) throws -> SoundUnit {
        let unit = try SoundUnit(componentDescription: SoundUnit.component)
        unit.maximumFramesToRender = AUAudioFrameCount(frames)
        unit.change(configure)
        try unit.allocateRenderResources()
        return unit
    }

    private func renderBench(_ name: String, unit: SoundUnit, input: (left: [Float], right: [Float])) -> Double {
        let frames = input.left.count
        let renderBlock = unit.internalRenderBlock
        let inLeft = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let inRight = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let outLeft = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let outRight = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer {
            inLeft.deallocate()
            inRight.deallocate()
            outLeft.deallocate()
            outRight.deallocate()
        }
        input.left.withUnsafeBufferPointer { if let base = $0.baseAddress { inLeft.update(from: base, count: frames) } }
        input.right.withUnsafeBufferPointer { if let base = $0.baseAddress { inRight.update(from: base, count: frames) } }

        let abl = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(abl.unsafeMutablePointer) }
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        let pull: AURenderPullInputBlock = { _, _, frameCount, _, inputData in
            let dst = UnsafeMutableAudioBufferListPointer(inputData)
            let bytes = Int(frameCount) * MemoryLayout<Float>.size
            if dst.count == 2, let l = dst[0].mData, let r = dst[1].mData {
                l.copyMemory(from: inLeft, byteCount: bytes)
                r.copyMemory(from: inRight, byteCount: bytes)
            }
            return noErr
        }
        // Settle unit state before timing
        for _ in 0..<8 {
            abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: outLeft)
            abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: outRight)
            var flags = AudioUnitRenderActionFlags()
            _ = renderBlock(&flags, &timestamp, AUAudioFrameCount(frames), 0, abl.unsafeMutablePointer, nil, pull)
            timestamp.mSampleTime += Double(frames)
        }
        return AudioBench.run(name, batch: 128) {
            abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: outLeft)
            abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: outRight)
            var flags = AudioUnitRenderActionFlags()
            _ = renderBlock(&flags, &timestamp, AUAudioFrameCount(frames), 0, abl.unsafeMutablePointer, nil, pull)
            timestamp.mSampleTime += Double(frames)
            return outLeft[frames - 1] + outRight[frames - 1]
        }
    }
}
