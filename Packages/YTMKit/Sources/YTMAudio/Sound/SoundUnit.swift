import Accelerate
import AVFoundation
import Synchronization

/// After the mixer, as Windows runs them in the device callback, so a change is heard at once rather than after
/// the few seconds already scheduled. In-process, so offline renders in tests run it too.
final class SoundUnit: AUAudioUnit {
    /// Registered once, before the first unit is made.
    static let component: AudioComponentDescription = {
        // 'lsnd' by 'Lily'.
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: 0x6c73_6e64, componentManufacturer: 0x4c69_6c79,
            componentFlags: 0, componentFlagsMask: 0
        )
        AUAudioUnit.registerSubclass(SoundUnit.self, as: description, name: "Lily: Sound", version: 1)
        return description
    }()

    private let storage = RenderStorage()
    private let controls = Controls()
    private let input: AUAudioUnitBus
    private let output: AUAudioUnitBus
    private lazy var inputArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [input])
    private lazy var outputArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [output])

    struct Pending: Sendable {
        /// Clamped, and flat while off.
        var equaliser = EqualiserBands.Gains(repeating: 0)
        /// The feed's share of a side's lows, 0 off
        var crossfeed: Float = 0
        var widen = false
        var mono = false
        /// From -1, the left side alone, to 1, the right.
        var balance: Float = 0
        /// Fades out over `PauseFade.seconds`, and back in to `level` once cleared.
        var paused = false
        /// 0 muted, 1 full, in between while the sleep timer fades.
        var level: Float = 1
        /// Bumped by a seek or a load, as Windows resets its output then.
        var resets: UInt64 = 0
    }

    private final class Controls: Sendable {
        let pending = Mutex(Pending())
        let changed = Atomic(true)

        func take() -> Pending? {
            // Leave the lock alone during steady playback, retry a busy one on the next pull
            guard changed.load(ordering: .acquiring) else { return nil }
            return pending.withLockIfAvailable { value in
                changed.store(false, ordering: .relaxed)
                return value
            }
        }
    }

    /// The block can outlive the unit, keep its buffers with it and through engine restarts
    private final class RenderStorage {
        let render = UnsafeMutablePointer<Render>.allocate(capacity: 1)

        init() {
            render.initialize(to: Render())
        }

        deinit {
            render.pointee.samples?.deallocate()
            render.pointee.limiter.deallocate()
            free(render.pointee.pulled.unsafeMutablePointer)
            render.deinitialize(count: 1)
            render.deallocate()
        }
    }

    /// The render thread's own, written elsewhere only while the unit is not rendering
    private struct Render {
        var rate = 0.0
        var resets: UInt64 = 0
        var equaliser = Equaliser()
        var stereo = Stereo()
        var fade = PauseFade()
        /// False until the first take, which starts the fade where it's headed.
        var settled = false
        var limiter = Limiter()
        var quiet = false
        /// The input is pulled into these, one channel after the other, `capacity` frames each.
        var samples: UnsafeMutablePointer<Float>?
        var capacity = 0
        let pulled = AudioBufferList.allocate(maximumBuffers: 2)

        mutating func take(_ wanted: Pending) {
            quiet = false
            equaliser.target = wanted.equaliser
            (stereo.crossfeed, stereo.widen, stereo.mono, stereo.balance) = (wanted.crossfeed, wanted.widen, wanted.mono, wanted.balance)
            fade.target = wanted.paused ? 0 : wanted.level.squareRoot()
            // So a unit made muted, paused or mid sleep fade never swells from full first.
            if !settled {
                fade.value = fade.target
                settled = true
            }
            if wanted.resets != resets {
                resets = wanted.resets
                // What follows a seek or load starts from no limiting, and with no lows of what came before.
                limiter.cut()
                stereo.reset()
                // So a seek or load while fading out stays silent.
                if wanted.paused { fade.value = 0 }
            }
        }

        mutating func process(_ left: UnsafeMutableBufferPointer<Float>, _ right: UnsafeMutableBufferPointer<Float>, silent: Bool) {
            equaliser.process(left, right, rate: rate)
            stereo.process(left, right, rate: rate)
            fade.process(left, right, rate: rate)
            // Last, after the boost, the equaliser and a crossfade's sum.
            limiter.process(left, right)
            // The last sound may have left in this pull. Only the next one can skip the effects.
            quiet = silent && fade.value == fade.target && equaliser.settledOnSilence && stereo.settledOnSilence && limiter.settledOnSilence
        }
    }

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        input = try AUAudioUnitBus(format: format)
        output = try AUAudioUnitBus(format: format)
        try super.init(componentDescription: componentDescription, options: options)
    }

    var wanted: Pending {
        controls.pending.withLock { $0 }
    }

    func change(_ body: (inout Pending) -> Void) {
        controls.pending.withLock { pending in
            body(&pending)
            controls.changed.store(true, ordering: .releasing)
        }
    }

    override var inputBusses: AUAudioUnitBusArray { inputArray }
    override var outputBusses: AUAudioUnitBusArray { outputArray }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        let render = storage.render
        let frames = Int(maximumFramesToRender)
        if frames > render.pointee.capacity {
            render.pointee.samples?.deallocate()
            render.pointee.samples = .allocate(capacity: frames * 2)
            render.pointee.capacity = frames
        }
        render.pointee.rate = output.format.sampleRate
        render.pointee.quiet = false
        render.pointee.limiter.prepare(rate: output.format.sampleRate)
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let (storage, controls) = (storage, controls)
        return { actions, timestamp, frameCount, _, outputData, _, pullInput in
            guard let pullInput else { return kAudioUnitErr_NoConnection }
            let frames = Int(frameCount)
            guard frames > 0 else { return noErr }
            let render = storage.render
            let capacity = render.pointee.capacity
            guard frames <= capacity, let samples = render.pointee.samples else { return kAudioUnitErr_TooManyFramesToProcess }
            let pulled = render.pointee.pulled
            let out = UnsafeMutableAudioBufferListPointer(outputData)
            let bytes = frameCount * 4
            guard out.count == 2,
                  out[0].mData == nil || out[0].mDataByteSize >= bytes,
                  out[1].mData == nil || out[1].mDataByteSize >= bytes else { return kAudio_ParamError }
            let left = out[0].mData ?? UnsafeMutableRawPointer(samples)
            let right = out[1].mData ?? UnsafeMutableRawPointer(samples + capacity)
            guard left != right else { return kAudio_ParamError }
            // Pull straight into the host's buffers, lending ours wherever it left one blank
            let leftBuffer = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: left)
            let rightBuffer = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: right)
            pulled.unsafeMutablePointer.pointee.mNumberBuffers = 2
            pulled[0] = leftBuffer
            pulled[1] = rightBuffer
            var flags = AudioUnitRenderActionFlags()
            let status = pullInput(&flags, timestamp, frameCount, 0, pulled.unsafeMutablePointer)
            guard status == noErr else { return status }
            let silent = flags.contains(.unitRenderAction_OutputIsSilence)
            if silent {
                memset(left, 0, Int(bytes))
                memset(right, 0, Int(bytes))
            } else {
                // Upstream may hand back its own memory, the filters can't write there
                guard pulled.count == 2, let l = pulled[0].mData, let r = pulled[1].mData,
                      pulled[0].mDataByteSize >= bytes, pulled[1].mDataByteSize >= bytes else { return kAudio_ParamError }
                if l != left || r != right {
                    SoundUnit.copyInput(l, r, to: left, right, frames: frames)
                }
            }
            out[0] = leftBuffer
            out[1] = rightBuffer
            if let wanted = controls.take() { render.pointee.take(wanted) }
            if silent, render.pointee.quiet {
                actions.pointee.insert(.unitRenderAction_OutputIsSilence)
                return noErr
            }
            actions.pointee.remove(.unitRenderAction_OutputIsSilence)
            render.pointee.process(
                UnsafeMutableBufferPointer(start: left.assumingMemoryBound(to: Float.self), count: frames),
                UnsafeMutableBufferPointer(start: right.assumingMemoryBound(to: Float.self), count: frames),
                silent: silent
            )
            return noErr
        }
    }

    private static func copyInput(
        _ l: UnsafeMutableRawPointer, _ r: UnsafeMutableRawPointer,
        to left: UnsafeMutableRawPointer, _ right: UnsafeMutableRawPointer, frames: Int
    ) {
        // A channel remap can hand our own buffers back in the opposite order
        if r == left, l == right {
            vDSP_vswap(left.assumingMemoryBound(to: Float.self), 1, right.assumingMemoryBound(to: Float.self), 1, vDSP_Length(frames))
            return
        }
        let bytes = frames * MemoryLayout<Float>.stride
        // Read a shared source before the other copy overwrites it
        if r == left { right.copyMemory(from: r, byteCount: bytes) }
        if l != left { left.copyMemory(from: l, byteCount: bytes) }
        if r != right, r != left { right.copyMemory(from: r, byteCount: bytes) }
    }
}
