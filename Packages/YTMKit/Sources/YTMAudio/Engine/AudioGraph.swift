import AVFoundation

/// Sample-exact gains and fades are applied to the buffers before scheduling, so one player is enough.
/// The sound unit fades pauses, mutes and the sleep timer, the mixer only gates a woken output over about 25 ms
final class AudioGraph {
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    private let mixer = AVAudioMixerNode()
    /// Made on demand so users at 1x with no reverb never spin up either AudioUnit
    private var timePitchNode: AVAudioUnitTimePitch?
    private var reverbNode: AVAudioUnitReverb?
    private let sound = AVAudioUnitEffect(audioComponentDescription: SoundUnit.component)
    private lazy var unit: SoundUnit? = Self.audioUnit(of: sound) as? SoundUnit
    private(set) var playerFormat: AVAudioFormat?
    private var silenced = false
    private(set) var speed = 1.0
    private var keepsPitch = true
    /// Set once the player's rate moves, as one that has played then keeps time at its old rate, and can fall silent
    private(set) var needsReplacing = false
    private var reverbPreset: AVAudioUnitReverbPreset?
    private var equalising = false
    private var flattenedAt: ContinuousClock.Instant?
    /// 0 dry to 1, with 0.5 the preset's own mix
    private var reverbMix: Float = 0.5

    /// Renders into `offlineFormat` on demand rather than to the device, for tests.
    init(offlineFormat: AVAudioFormat? = nil) {
        if let offlineFormat {
            try? engine.enableManualRenderingMode(.offline, format: offlineFormat, maximumFrameCount: 4_096)
        }
        for node in [player, mixer, sound] {
            engine.attach(node)
        }
        connectOutput()
    }

    /// Call again after the output device changes.
    func connectOutput() {
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let format = AVAudioFormat(standardFormatWithSampleRate: rate > 0 ? rate : 48_000, channels: 2)
        // A standard format gives the engine no reason to refuse
        // Unless it stretches the time-pitch stays out, leaving the decoder's sound untouched
        var chain: [AVAudioNode] = [mixer]
        if stretches { chain.append(ensuredTimePitch()) }
        // Ahead of the limiter, which catches the level it adds
        if reverbPreset != nil { chain.append(ensuredReverb()) }
        chain += [sound, engine.outputNode]
        for (node, next) in zip(chain, chain.dropFirst()) {
            _ = connect(node, to: next, format: format)
        }
    }

    private func ensuredTimePitch() -> AVAudioUnitTimePitch {
        if let timePitchNode { return timePitchNode }
        let node = AVAudioUnitTimePitch()
        engine.attach(node)
        timePitchNode = node
        return node
    }

    private func ensuredReverb() -> AVAudioUnitReverb {
        if let reverbNode { return reverbNode }
        let node = AVAudioUnitReverb()
        engine.attach(node)
        reverbNode = node
        return node
    }

    /// The player must be stopped, so a change of rate leaves a short gap. False if the engine refused.
    func connectPlayer(_ format: AVAudioFormat) -> Bool {
        // The player never converts, so naming another rate plays the frames at it through the mixer's own converter
        let played = playerSpeed == 1
            ? format : AVAudioFormat(standardFormatWithSampleRate: format.sampleRate * playerSpeed, channels: format.channelCount)
        guard let played, connect(player, to: mixer, format: played) else { return false }
        playerFormat = format
        return true
    }

    /// iOS 26 has only the raising form. It is safe with what arrives here, standard float stereo at a positive rate,
    /// but raises if anything other than a mixer input changes while the engine runs.
    private func connect(_ node: AVAudioNode, to next: AVAudioNode, format: AVAudioFormat?) -> Bool {
        guard #available(iOS 27, *) else {
            // After a device change the engine may already have been restarted; the seek that follows starts it again.
            if engine.isRunning, !(next is AVAudioMixerNode) { engine.stop() }
            engine.connect(node, to: next, fromBus: 0, toBus: 0, format: format)
            return true
        }
        return (try? engine.connectNode(node, to: next, fromBus: 0, toBus: 0, format: format)) != nil
    }

    /// False if the player refused. On iOS 26, play() raises unless the player is connected and the engine running;
    /// the engine can stop between `start` and here when the system takes the output.
    func play() -> Bool {
        guard #available(iOS 27, *) else {
            guard engine.isRunning else { return false }
            player.play()
            return true
        }
        return (try? player.playAudio()) != nil
    }

    func start() -> Bool {
        guard !engine.isRunning else { return true }
        engine.prepare()
        return (try? engine.start()) != nil
    }

    /// 0 muted, 1 full, in between while the sleep timer fades.
    func setLevel(_ level: Float) {
        let level = min(max(level, 0), 1)
        unit?.change { $0.level = level }
    }

    func setPaused(_ paused: Bool) {
        unit?.change { $0.paused = paused }
    }

    /// Past the pause fade, over the mixer's ~25 ms ramp, for an output woken before there's anything to play.
    func setSilenced(_ silenced: Bool) {
        self.silenced = silenced
        mixer.outputVolume = silenced ? 0 : 1
    }

    /// Glides to the new gains; off, it glides to flat and rings out before resting.
    func setEqualiser(enabled: Bool, gains: [Float]) {
        let gains = enabled ? EqualiserBands.clamped(gains) : EqualiserBands.Gains(repeating: 0)
        let active = gains.indices.contains { gains[$0] != 0 }
        if equalising && !active { flattenedAt = .now }
        equalising = active
        unit?.change { $0.equaliser = gains }
    }

    /// Balance from -1, the left side alone, to 1, the right. Each change ramps in over 50 ms.
    func setStereo(crossfeed: Float, widen: Bool, mono: Bool, balance: Float) {
        let balance = min(max(balance, -1), 1)
        unit?.change { ($0.crossfeed, $0.widen, $0.mono, $0.balance) = (crossfeed, widen, mono, balance) }
    }

    /// Whether the time-pitch is in the path
    private var stretches: Bool { keepsPitch && speed != 1 }
    /// How fast the player itself runs, the pitch moving with it as on a record
    private var playerSpeed: Double { keepsPitch ? 1 : speed }

    /// True if the time-pitch joined or left the path or the player's rate moved, which stops the engine
    func setSpeed(_ speed: Double, keepingPitch: Bool = true) -> Bool {
        let (stretched, played) = (stretches, playerSpeed)
        (self.speed, keepsPitch) = (speed, keepingPitch)
        if stretches { ensuredTimePitch().rate = Float(speed) }
        if playerSpeed != played, playerFormat != nil { needsReplacing = true }
        guard stretches != stretched || playerSpeed != played else { return false }
        rewire()
        return true
    }

    /// True if the reverb joined or left the path, which stops the engine
    func setReverb(_ preset: AVAudioUnitReverbPreset?) -> Bool {
        let rewired = (preset == nil) != (reverbPreset == nil)
        reverbPreset = preset
        if let preset {
            let reverb = ensuredReverb()
            // loadFactoryPreset is ignored once connected
            let reverbUnit = Self.audioUnit(of: reverb)
            if let factory = reverbUnit.factoryPresets?.first(where: { $0.number == preset.rawValue }) {
                reverbUnit.currentPreset = factory
            }
            // After the preset, which sets its own mix
            applyMix(preset, on: reverb)
        }
        guard rewired else { return false }
        rewire()
        return true
    }

    /// Live, and never rewires, so a mix of 0 keeps the reverb in the path, bypassed
    func setReverbMix(_ mix: Float) {
        reverbMix = min(max(mix, 0), 1)
        if let reverbPreset, let reverbNode { applyMix(reverbPreset, on: reverbNode) }
    }

    /// Bypassed at 0, where it's all dry anyway, so it stops rendering a tail nobody hears
    private func applyMix(_ preset: AVAudioUnitReverbPreset, on reverb: AVAudioUnitReverb) {
        reverb.wetDryMix = Self.wetDryMix(preset, mix: reverbMix)
        reverb.bypass = reverbMix == 0
    }

    /// Percent wet, lower for longer tails, the unit crossfades dry and wet rather than adding so it caps at all wet
    private static func wetDryMix(_ preset: AVAudioUnitReverbPreset, mix: Float) -> Float {
        let base: Float = switch preset {
        case .mediumRoom: 40
        case .mediumHall: 35
        default: 30
        }
        return min(base * mix * 2, 100)
    }

    private func rewire() {
        engine.stop()
        if !stretches, let timePitch = timePitchNode {
            engine.detach(timePitch)
            timePitchNode = nil
        }
        if reverbPreset == nil, let reverb = reverbNode {
            engine.detach(reverb)
            reverbNode = nil
        }
        connectOutput()
    }

    /// With the player stopped, held sound and the reverb's tail ring on unless `dropping`
    func resetSound(dropping: Bool) {
        guard dropping || (!stretches && reverbPreset == nil) else { return }
        unit?.change { $0.resets &+= 1 }
        if stretches { timePitchNode?.reset() }
        // Leaves about a tenth of the tail, which the new sound covers
        if reverbPreset != nil { reverbNode?.reset() }
    }

    /// Song seconds the time-pitch holds, measured as it reports no latency, within 6 ms at the speeds Settings offers
    static let heldSeconds = 0.085

    /// Song seconds of the player's sound not yet heard
    var held: Double {
        stretches ? Self.heldSeconds : 0
    }

    func adoptSettings(of old: AudioGraph) {
        setSilenced(old.silenced)
        if let wanted = old.unit?.wanted { unit?.change { $0 = wanted } }
        equalising = old.equalising
        flattenedAt = old.flattenedAt
        _ = setSpeed(old.speed, keepingPitch: old.keepsPitch)
        reverbMix = old.reverbMix
        _ = setReverb(old.reverbPreset)
    }

    /// The host time is nil when the device gives none.
    func renderedSample() -> (sample: Int64, hostTime: UInt64?)? {
        // Neither is valid before a new engine's first render, and asking then raises
        guard let nodeTime = player.lastRenderTime, nodeTime.isSampleTimeValid || nodeTime.isHostTimeValid,
              let time = player.playerTime(forNodeTime: nodeTime) else { return nil }
        return (time.sampleTime, nodeTime.isHostTimeValid ? nodeTime.hostTime : nil)
    }

    /// Seconds already sent to the device, past a stop's reach
    var renderSeconds: Double {
        guard engine.isInManualRenderingMode else {
            #if os(iOS)
            return AVAudioSession.sharedInstance().ioBufferDuration
            #else
            return 0
            #endif
        }
        guard let last = player.lastRenderTime else { return 0 }
        return Double(engine.manualRenderingSampleTime - last.sampleTime) / last.sampleRate
    }

    /// A 31 Hz band at full boost takes nearly half a second to die away
    static let equaliserTail = 0.5
    /// Bounded tail for an active reverb so the hardware output stops instead of waiting out the 30 s idle cap
    static let reverbTail = 5.0

    var drainDelay: DispatchTimeInterval? {
        let ringing = equalising || flattenedAt.map { .now - $0 < .seconds(Self.equaliserTail) } == true
        let reverb = reverbPreset != nil && reverbMix > 0 ? Self.reverbTail : 0
        // The device can have a buffer in hand and another on its way
        let delay = player.outputPresentationLatency + 2 * renderSeconds + held / speed + Limiter.lookaheadSeconds
            + (ringing ? Self.equaliserTail : 0) + reverb
        guard (0...30).contains(delay) else { return nil }
        return .milliseconds(Int((delay * 1_000).rounded(.up)) + 50)
    }

    private static func audioUnit(of node: AVAudioUnit) -> AUAudioUnit {
        guard #available(iOS 27, macOS 27, *) else { return node.auAudioUnit }
        return node.withAUAudioUnit { copy $0 }
    }
}
