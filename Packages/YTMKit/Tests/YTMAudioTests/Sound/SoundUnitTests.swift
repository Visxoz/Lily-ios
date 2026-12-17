import AVFoundation
import Testing
@testable import YTMAudio

struct SoundUnitTests {
    private final class Host {
        let frames = 512
        let unit: SoundUnit
        let render: AUInternalRenderBlock
        let source: UnsafeMutablePointer<Float>
        let output: UnsafeMutableAudioBufferListPointer
        private var time = AudioTimeStamp()
        private(set) var flags = AudioUnitRenderActionFlags()

        init() throws {
            let unit = try SoundUnit(componentDescription: SoundUnit.component)
            unit.maximumFramesToRender = AUAudioFrameCount(frames)
            try unit.allocateRenderResources()
            self.unit = unit
            render = unit.internalRenderBlock
            source = .allocate(capacity: 2 * frames)
            source.initialize(repeating: 0.25, count: frames)
            (source + frames).initialize(repeating: -0.5, count: frames)
            output = AudioBufferList.allocate(maximumBuffers: 2)
            for i in 0..<2 { output[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil) }
            time.mFlags = .sampleTimeValid
        }

        deinit {
            unit.deallocateRenderResources()
            source.deallocate()
            free(output.unsafeMutablePointer)
        }

        var supply: AURenderPullInputBlock {
            let source = self.source
            return { _, _, count, _, data in
                let buffers = UnsafeMutableAudioBufferListPointer(data)
                buffers[0].mData = UnsafeMutableRawPointer(source)
                buffers[1].mData = UnsafeMutableRawPointer(source + Int(count))
                return noErr
            }
        }

        func run(_ pull: @escaping AURenderPullInputBlock) -> OSStatus {
            let status = render(&flags, &time, AUAudioFrameCount(frames), 0, output.unsafeMutablePointer, nil, pull)
            time.mSampleTime += Double(frames)
            return status
        }

        func samples(_ channel: Int) throws -> [Float] {
            let pointer = try #require(output[channel].mData)
            try #require(output[channel].mDataByteSize == frames * MemoryLayout<Float>.size)
            return Array(UnsafeBufferPointer(start: pointer.assumingMemoryBound(to: Float.self), count: frames))
        }
    }

    @Test func flaggedSilenceMatchesZeroSamplesAcrossTailsAndControlChanges() throws {
        let flagged = try Host()
        let explicit = try Host()
        let silent: AURenderPullInputBlock = { flags, _, _, _, _ in
            flags.pointee.insert(.unitRenderAction_OutputIsSilence)
            return noErr
        }
        let zero: AURenderPullInputBlock = { _, _, _, _, data in
            for buffer in UnsafeMutableAudioBufferListPointer(data) {
                buffer.mData?.initializeMemory(as: UInt8.self, repeating: 0, count: Int(buffer.mDataByteSize))
            }
            return noErr
        }
        for host in [flagged, explicit] {
            host.source[host.frames - 1] = 2
            host.unit.change {
                $0.equaliser = EqualiserBands.clamped([8, -3, 2, 4])
                $0.crossfeed = 0.25
                $0.widen = true
            }
        }
        let flag = AudioUnitRenderActionFlags.unitRenderAction_OutputIsSilence
        for block in 0..<340 {
            if block == 260 {
                #expect(flagged.flags.contains(flag))
                for host in [flagged, explicit] {
                    host.unit.change {
                        $0.level = 0.4
                        $0.mono = true
                        $0.equaliser = EqualiserBands.clamped([1, 2])
                    }
                }
            }
            let sound = block < 10 || block >= 315
            #expect(flagged.run(sound ? flagged.supply : silent) == noErr)
            #expect(explicit.run(sound ? explicit.supply : zero) == noErr)
            if sound || block == 10 || block == 260 { #expect(!flagged.flags.contains(flag)) }
            for channel in 0..<2 {
                let samples = try flagged.samples(channel)
                let expected = try explicit.samples(channel)
                #expect(samples == expected)
                if flagged.flags.contains(flag) { #expect(samples.allSatisfy { $0 == 0 }) }
            }
        }
    }

    @Test func borrowsOutputButLeavesUpstreamUntouched() throws {
        let host = try Host()
        let held = Limiter.delay(rate: 48_000)
        #expect(host.run(host.supply) == noErr)
        for (channel, value) in [Float(0.25), -0.5].enumerated() {
            let source = host.source + channel * host.frames
            #expect(host.output[channel].mData != UnsafeMutableRawPointer(source))
            #expect(UnsafeBufferPointer(start: source, count: host.frames).allSatisfy { $0 == value })
            let samples = try host.samples(channel)
            #expect(samples.prefix(held).allSatisfy { $0 == 0 })
            #expect(samples.dropFirst(held).allSatisfy { $0 == value })
        }

        // Silence upstream still has a little sound to come out of the delay
        let status = host.run { flags, _, _, _, _ in
            flags.pointee.insert(.unitRenderAction_OutputIsSilence)
            return noErr
        }
        #expect(status == noErr)
        let tail = try host.samples(1)
        #expect(tail.prefix(held).allSatisfy { $0 == -0.5 })
        #expect(tail.dropFirst(held).allSatisfy { $0 == 0 })
    }

    @Test func refusesShortOrAliasedBuffersBeforeProcessing() throws {
        let host = try Host()
        host.output[0].mData = UnsafeMutableRawPointer(host.source)
        host.output[0].mDataByteSize = 4
        #expect(host.run(host.supply) == kAudio_ParamError)
        host.output[0].mDataByteSize = UInt32(host.frames * 4)
        host.output[1] = host.output[0]
        #expect(host.run(host.supply) == kAudio_ParamError)
        host.output[0].mData = nil
        host.output[1].mData = nil
        let status = host.run { _, _, _, _, data in
            UnsafeMutableAudioBufferListPointer(data)[1].mDataByteSize = 4
            return noErr
        }
        #expect(status == kAudio_ParamError)
        #expect(host.run(host.supply) == noErr)
    }

    @Test(arguments: [false, true])
    func preservesBothChannelsWhenInputReusesTheOppositeSide(swapBoth: Bool) throws {
        let host = try Host()
        let external = UnsafeMutableRawPointer(host.source + host.frames)
        let status = host.run { _, _, frames, _, data in
            let buffers = UnsafeMutableAudioBufferListPointer(data)
            guard let l = buffers[0].mData, let r = buffers[1].mData else { return kAudio_ParamError }
            l.assumingMemoryBound(to: Float.self).update(repeating: 0.25, count: Int(frames))
            r.assumingMemoryBound(to: Float.self).update(repeating: -0.5, count: Int(frames))
            buffers[0].mData = swapBoth ? r : external
            buffers[1].mData = l
            return noErr
        }
        #expect(status == noErr)
        let held = Limiter.delay(rate: 48_000)
        let left = try host.samples(0)
        let right = try host.samples(1)
        #expect(left.dropFirst(held).allSatisfy { $0 == -0.5 })
        #expect(right.dropFirst(held).allSatisfy { $0 == 0.25 })
    }

    @Test func changesReachTheSameRenderBlockAndTheLatestWins() throws {
        let host = try Host()
        host.unit.change { $0.level = 0 }
        #expect(host.run(host.supply) == noErr)
        let muted = try host.samples(0)
        #expect(muted.allSatisfy { $0 == 0 })
        host.unit.change { $0.level = 0.25 }
        host.unit.change { $0.level = 1 }
        for _ in 0..<21 { #expect(host.run(host.supply) == noErr) }
        let full = try host.samples(0)
        #expect(full.allSatisfy { $0 == 0.25 })
        host.unit.change {
            $0.paused = true
            $0.resets &+= 1
        }
        #expect(host.run(host.supply) == noErr)
        let paused = try host.samples(0)
        #expect(paused.dropFirst(Limiter.delay(rate: 48_000)).allSatisfy { $0 == 0 })
    }
}
