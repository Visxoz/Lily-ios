import AVFoundation

/// Sample-exact gains and fades are applied to the buffers before scheduling, so one player is enough.
/// The mixer smooths every volume change over about 25 ms, so pausing and muting never click.
final class AudioGraph {
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    private let mixer = AVAudioMixerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let reverb = AVAudioUnitReverb()
    private let sound = AVAudioUnitEffect(audioComponentDescription: SoundUnit.component)
    private(set) var playerFormat: AVAudioFormat?
    private var level: Float = 1
    private var silenced = false
    private(set) var speed = 1.0
    private var pitch = 0
    private var reverbPreset: AVAudioUnitReverbPreset?

    /// Renders into `offlineFormat` on demand rather than to the device, for tests.
    init(offlineFormat: AVAudioFormat? = nil) {
        if let offlineFormat {
            try? engine.enableManualRenderingMode(.offline, format: offlineFormat, maximumFrameCount: 4_096)
        }
        for node in [player, mixer, timePitch, reverb, sound] {
            engine.attach(node)
        }
        connectOutput()
    }

    /// Call again after the output device changes.
    func connectOutput() {
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let format = AVAudioFormat(standardFormatWithSampleRate: rate > 0 ? rate : 48_000, channels: 2)
        // A standard format gives the engine no reason to refuse
        // At 1x and no shift the time-pitch stays out, leaving the decoder's sound untouched
        var chain: [AVAudioNode] = [mixer]
        if stretching { chain.append(timePitch) }
        // Ahead of the limiter, which catches the level it adds
        if reverbPreset != nil { chain.append(reverb) }
        chain += [sound, engine.outputNode]
        for (node, next) in zip(chain, chain.dropFirst()) {
            _ = connect(node, to: next, format: format)
        }
    }

    /// The player must be stopped, so a change of rate leaves a short gap. False if the engine refused.
    func connectPlayer(_ format: AVAudioFormat) -> Bool {
        guard connect(player, to: mixer, format: format) else { return false }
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
        do {
            try engine.start()
            return true
        } catch {
            return false
        }
    }

    /// 0 muted, 1 otherwise.
    func setLevel(_ level: Float) {
        self.level = level
        applyVolume()
    }

    func setSilenced(_ silenced: Bool) {
        self.silenced = silenced
        applyVolume()
    }

    /// Glides to the new gains; off, it glides to flat and rings out before resting.
    func setEqualiser(enabled: Bool, gains: [Float]) {
        let gains = enabled ? EqualiserBands.clamped(gains) : EqualiserBands.Gains(repeating: 0)
        unit?.change { $0.equaliser = gains }
    }

    /// Balance from -1, the left side alone, to 1, the right. Each change ramps in over 50 ms.
    func setStereo(crossfeed: Bool, widen: Bool, mono: Bool, balance: Float) {
        let balance = min(max(balance, -1), 1)
        unit?.change { ($0.crossfeed, $0.widen, $0.mono, $0.balance) = (crossfeed, widen, mono, balance) }
    }

    /// True if the time-pitch joined or left the path, which stops the engine
    func setSpeed(_ speed: Double) -> Bool {
        let was = stretching
        self.speed = speed
        timePitch.rate = Float(speed)
        return rewireTimePitch(was)
    }

    /// In semitones, true as for setSpeed
    func setPitch(_ semitones: Int) -> Bool {
        let was = stretching
        pitch = semitones
        timePitch.pitch = Float(semitones * 100)
        return rewireTimePitch(was)
    }

    /// Whether the time pitch unit is in the path
    private var stretching: Bool { speed != 1 || pitch != 0 }

    private func rewireTimePitch(_ was: Bool) -> Bool {
        guard stretching != was else { return false }
        // So sound held from a stretch at the old speed never plays
        rewire(resetting: timePitch)
        return true
    }

    /// True if the reverb joined or left the path, which stops the engine
    func setReverb(_ preset: AVAudioUnitReverbPreset?) -> Bool {
        let rewired = (preset == nil) != (reverbPreset == nil)
        reverbPreset = preset
        if let preset {
            // loadFactoryPreset is ignored once connected
            let reverbUnit = Self.audioUnit(of: reverb)
            if let factory = reverbUnit.factoryPresets?.first(where: { $0.number == preset.rawValue }) {
                reverbUnit.currentPreset = factory
            }
            // After the preset, which sets its own mix
            reverb.wetDryMix = Self.wetDryMix(preset)
        }
        guard rewired else { return false }
        rewire(resetting: reverb)
        return true
    }

    /// Percent wet, lower for longer tails
    private static func wetDryMix(_ preset: AVAudioUnitReverbPreset) -> Float {
        switch preset {
        case .mediumRoom: 40
        case .mediumHall: 35
        default: 30
        }
    }

    private func rewire(resetting node: AVAudioNode) {
        engine.stop()
        node.reset()
        connectOutput()
    }

    /// With the player stopped, held sound and the reverb's tail ring on unless `dropping`
    func resetSound(dropping: Bool) {
        guard dropping || (!stretching && reverbPreset == nil) else { return }
        unit?.change { $0.resets &+= 1 }
        if stretching { timePitch.reset() }
        // Leaves about a tenth of the tail, which the new sound covers
        if reverbPreset != nil { reverb.reset() }
    }

    /// Song seconds the time-pitch holds, measured as it reports no latency, within 6 ms at the speeds Settings offers
    static let heldSeconds = 0.085

    /// Song seconds of the player's sound not yet heard
    var held: Double {
        stretching ? Self.heldSeconds : 0
    }

    func adoptSettings(of old: AudioGraph) {
        setLevel(old.level)
        if let wanted = old.unit?.wanted { unit?.change { $0 = wanted } }
        _ = setSpeed(old.speed)
        _ = setPitch(old.pitch)
        _ = setReverb(old.reverbPreset)
    }

    /// The host time is nil when the device gives none.
    func renderedSample() -> (sample: Int64, hostTime: UInt64?)? {
        guard let nodeTime = player.lastRenderTime, let time = player.playerTime(forNodeTime: nodeTime) else { return nil }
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

    /// Always ours, as the component is registered to it.
    private var unit: SoundUnit? {
        Self.audioUnit(of: sound) as? SoundUnit
    }

    private static func audioUnit(of node: AVAudioUnit) -> AUAudioUnit {
        guard #available(iOS 27, macOS 27, *) else { return node.auAudioUnit }
        return node.withAUAudioUnit { copy $0 }
    }

    private func applyVolume() {
        mixer.outputVolume = silenced ? 0 : level
    }
}
