import AVFoundation
import Synchronization

/// Runs on its own serial queue, never the main actor, and keeps only a few seconds of sound in memory.
actor PlaybackEngine {
    /// Stamped with the `play` or `stop` it follows, so the player can drop stale events.
    struct Stamped: Sendable {
        let session: UInt64
        let event: AudioEvent
    }

    enum Output: Sendable {
        case device
        case offline(sampleRate: Double)
    }

    nonisolated let clock = PlaybackClock()
    nonisolated let queue = DispatchSerialQueue(label: "Lily.audio", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    static let bufferSeconds = 1.0
    static let aheadSeconds = 4.0
    /// Slack past the pause fade and the device's buffers before the output stops.
    static let pauseRamp = DispatchTimeInterval.milliseconds(50)
    /// After this long with nothing playing, the output stops so the device can sleep.
    static let idleAfter = DispatchTimeInterval.seconds(30)
    /// Shorter idle wait for a pre-started output so a failed resolve doesn't hold hardware awake
    static let prepareIdleAfter = DispatchTimeInterval.seconds(10)
    /// The fade-in after a start, seek or stall: about one device callback.
    static let fadeInSeconds = 0.01

    /// Made on the engine's queue at first use, as both reach for the system.
    lazy var graph = makeGraph()
    lazy var cache = AudioCache(cacheLocation, index: cacheIndex)
    private let output: Output
    private let cacheLocation: AudioCache.Location
    private nonisolated let cacheIndex: AudioCache.Index
    let source: any ByteSource
    let events: AsyncStream<Stamped>.Continuation
    var progress: Progress?
    private var observers: [any NSObjectProtocol] = []

    var session: UInt64 = 0
    var heard: Track? {
        didSet {
            heard?.promoteFromUpcoming(paused: paused)
            retire(oldValue)
        }
    }

    /// The one heard, or the next once it follows on the same player.
    var producing: Track? {
        didSet {
            producing?.promoteFromUpcoming(paused: paused)
            retire(oldValue)
        }
    }
    var next: Track?
    var warmed: Warmed?
    var guessed: Warmed?
    /// The level items are normalised to, a gain on YouTube's reference loudness (0.5 is 6 dB under); nil for none.
    var normalise: Float? = 1 {
        didSet {
            if normalise != oldValue { refreshAutomix() }
        }
    }
    var pauseOnUnplug = true
    /// Cuts silence before each item's first sound and after its last, never inside it
    var skipSilence = false
    /// How `next` follows the item heard.
    var nextTransition = Transition.gapless
    /// Where the item heard and `next` are sung, for Automix.
    var nextSung = Sung()
    /// The optional Beat This! download takes first pick of the beat grid.
    var beatTracker: (any BeatTracking)?
    var modelWorkAllowed: @Sendable () -> Bool = { MusicReading.allowsPrediction }
    var musicReader: (any MusicReadingSource)?
    var singingReader: (any VocalReadingSource)?
    var foregroundScan: AsyncStream<MusicReading>.Continuation?
    nonisolated let backgroundFlag = Atomic(false)
    nonisolated var automixInBackground: Bool { backgroundFlag.load(ordering: .relaxed) }
    var readingMusic = false
    /// Background Core ML warm-up task, cancelled on model change or shutdown
    var beatPrepareTask: Task<Void, Never>?
    var beatPreparationPending = false
    var plan: FadePlan?
    var fade: Fade? {
        didSet { retire(oldValue?.from) }
    }
    /// Still sounding while the item skipped to opens
    var skippedFrom: Track?
    /// The skip under way echoes the outgoing item out, as Automix would a hard ending
    var skipEchoes = false
    /// Bumped on every blended skip/seek so stale timers cannot cut a newer skip
    var skipToken: UInt64 = 0
    /// The item heard has ended, and the next is still opening.
    var awaitingNext = false
    /// The A-B loop in song seconds, which holds off any fade or next
    var loop: ClosedRange<Double>?
    /// What followed the loop's end, faded out under its start once the jump's made
    var loopTail: LoopTail?

    /// Oldest first.
    var scheduled: [Scheduled] = []
    /// Rendered full-size buffers kept for reuse so playback avoids 384 KB VM churn every second
    var bufferPool: [AVAudioPCMBuffer] = []
    static let maxPooledBuffers = 5
    var aheadFrames = 0
    /// Frames scheduled since the player last started, its timeline.
    var playerFrames: Int64 = 0
    /// Bumped as the player or the output stops, so completions of its old buffers are ignored.
    var generation = 0 {
        didSet { cancelIdleStop() }
    }
    var playerRunning = false
    /// The next buffer's fade-in seconds
    var fadeInNext: Double? = PlaybackEngine.fadeInSeconds
    var paused = false {
        didSet {
            heard?.loader.setPaused(paused)
            if let producing, producing !== heard {
                producing.loader.setPaused(paused)
            }
            next?.loader.setPaused(paused)
        }
    }
    var buffering = false
    /// Bumped by every pause and resume, so a stale delayed stop does nothing.
    var pauseToken = 0
    var pauseRamp = PlaybackEngine.pauseRamp
    private var idleStop: (any DispatchSourceTimer)?
    var prepareIdleAfter = PlaybackEngine.prepareIdleAfter
    /// Safety-net sleep after `.finished` if the caller never follows up with `play()` or `stop()`
    var finishGrace = PlaybackEngine.idleAfter

    struct Scheduled {
        let track: Track
        let buffer: AVAudioPCMBuffer
        /// The item frame of its first frame.
        let first: Int64
        let frames: Int
        /// The item frames its frames play, which a deck packs more or fewer of.
        let song: Int64
        /// Its first frame on the player's timeline.
        var start: Int64 = 0
    }

    struct LoopTail {
        let buffer: AVAudioPCMBuffer
        var jumped = false
        /// Frames of the fade already mixed under the loop's start
        var faded = 0
    }

    init(output: Output, source: any ByteSource, cache: AudioCache.Location, events: AsyncStream<Stamped>.Continuation) {
        self.output = output
        self.source = source
        cacheLocation = cache
        cacheIndex = AudioCache.Index(directory: cache.directory)
        self.events = events
        #if canImport(MusicUnderstanding)
        if case .device = output, #available(iOS 27, macOS 27, *) {
            musicReader = MusicReader()
        }
        #endif
    }

    private func makeGraph() -> AudioGraph {
        guard case .offline(let rate) = output else { return AudioGraph() }
        return AudioGraph(offlineFormat: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
    }

    /// Runs `operation` on the engine's queue, in the order sent.
    nonisolated func send(_ operation: @escaping @Sendable (isolated PlaybackEngine) -> Void) {
        queue.async { self.assumeIsolated(operation) }
    }

    /// Cancels a track once no active slot holds it, so a parked paced loader never leaks
    private func retire(_ track: Track?) {
        guard let track, track !== heard, track !== producing, track !== next,
              track !== skippedFrom, track !== fade?.from else { return }
        track.cancel()
    }

    func emit(_ event: AudioEvent) {
        events.yield(Stamped(session: session, event: event))
    }

    // MARK: Commands

    /// Wakes the output early while a stream resolves, silenced so nothing clicks before `play`
    func prepare() {
        guard heard == nil else { return }
        observeOutputChanges()
        graph.setSilenced(true)
        if !graph.engine.isRunning {
            guard graph.start() else { return }
        }
        stopOutputWhenIdle(after: prepareIdleAfter)
    }

    func play(_ item: AudioItem, from seconds: Double, paused: Bool, blending: Bool = false, echoing: Bool = false, session: UInt64) {
        self.session = session
        // Before the blend, which skips `clear`
        loop = nil
        if blending, !paused, blend(into: item, from: seconds, echoing: echoing) { return }
        observeOutputChanges()
        clear(keeping: item)
        self.paused = paused
        pauseToken += 1
        graph.setSilenced(false)
        graph.setPaused(paused)
        // As a pause does, so iOS stops counting a song loaded paused as playing.
        if paused { stopOutput() }
        guard let track = open(item, at: seconds, announcingStart: true) else {
            failOpen()
            return
        }
        // Sent after the download's first job, so the output wakes while the first range is in flight, not after it.
        if !paused { send { if $0.session == session, $0.heard != nil, !$0.paused { _ = $0.graph.start() } } }
        hear(track, from: seconds)
        // Said afresh for the new item
        buffering = false
        updateBuffering()
    }

    /// Clock held until its first sound
    func hear(_ track: Track, from seconds: Double) {
        heard = track
        producing = track
        loopTail = nil
        clock.pin(seconds, since: nil)
        describeHeard()
    }

    func setNext(_ item: AudioItem?, _ transition: Transition, sung: Sung = Sung(), session: UInt64) {
        guard session == self.session, heard != nil else { return }
        dropNext(keeping: item)
        next = item.flatMap { open($0, at: 0, announcingStart: false, upcoming: true) }
        // A change of next alone keeps the tail's analysis, done or under way
        if nextTransition == .automix, transition != .automix { producing?.resetBeats() }
        nextTransition = transition
        nextSung = sung
        // The item heard ended waiting for the next, which is gone.
        if next == nil, awaitingNext {
            awaitingNext = false
            finish()
        }
    }

    /// `joining` remakes the schedule back to back, unbroken only from the frame after the last render at 1x
    func seek(to seconds: Double, joining: Bool = false, session: UInt64) {
        guard session == self.session, let heard else { return }
        // A seek lands in the item heard, so a next that already follows it is dropped; the controller queues it again.
        if let switched = producing, switched !== heard {
            keepWarm(switched)
            emit(.nextDropped)
        }
        producing = heard
        fade = nil
        plan = nil
        // A tail already jumped would fade under the join otherwise
        loopTail = nil
        awaitingNext = false
        heard.resetRate()
        heard.seek(to: max(seconds, 0))
        clock.pin(max(seconds, 0), since: nil)
        if joining, joinPlayer() {
            fill()
        } else {
            restartPlayer(dropping: true)
        }
    }

    /// A loop already behind the sound jumps back at once, sound queued past a new end or a jump the change undoes is
    /// made again from where it plays, as the player can't take back single buffers
    func setLoop(_ span: ClosedRange<Double>?, session: UInt64) {
        // A shorter one would jump back before the start's queued, over and over
        guard session == self.session, let heard, span != loop,
              span.map({ $0.lowerBound >= 0 && $0.upperBound - $0.lowerBound >= AudioPlayer.shortestLoop }) != false else { return }
        loop = span
        plan = nil
        let sound = unrendered(heard)
        let at = sound.map { Double($0.frame) / $0.rate } ?? clock.position()
        if let span, at >= span.upperBound {
            seek(to: span.lowerBound, blending: true, session: session)
        } else if producing !== heard || fade != nil || !runsOn(heard, within: span) {
            // As a skip's blend, off 1x held sound would double, and a deck holds frames the decoder has passed
            let joining = sound != nil && !paused && graph.speed == 1 && fade == nil && heard.deck == nil
            seek(to: at, joining: joining, session: session)
        }
    }

    /// The sound queued of `track` runs on unbroken to where it decodes, short of `span`'s end
    private func runsOn(_ track: Track, within span: ClosedRange<Double>?) -> Bool {
        // Nothing queued, so nextBuffer meets the new end itself, unless a tail it began holds frames
        guard let run = queuedRun(of: track) else { return loopTail == nil }
        guard let rate = track.sampleRate else { return false }
        return run.whole && run.end == track.position && span.map { run.end <= Int64(($0.upperBound * rate).rounded()) } != false
    }

    func pause() {
        paused = true
        pauseToken += 1
        let token = pauseToken
        graph.setPaused(true)
        let quiet = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: PauseFade.seconds)
        // Past the time-pitch, so a buffer for the fade to start and one to play out, long on a locked phone
        queue.asyncAfter(deadline: .now() + PauseFade.seconds + 2 * graph.renderSeconds + pauseRamp) { [weak self] in
            guard let self else { return }
            self.assumeIsolated { engine in
                guard engine.paused, engine.pauseToken == token else { return }
                // iOS counts a running output as playing, so a second AirPods squeeze would pause again. Between
                // songs it waits, as a stopped output lets iOS suspend the app mid-fetch.
                if engine.heard == nil {
                    engine.stopOutputWhenIdle(after: engine.prepareIdleAfter)
                } else {
                    // Back to where the fade went quiet, so resume skips none of the silence drained since
                    let faded = engine.clock.position(at: quiet)
                    engine.stopOutput(unlessInterrupted: true)
                    engine.clock.pin(faded, since: nil)
                }
            }
        }
        updateBuffering()
    }

    /// Tidies up after `open` fails before a track sounds, leaving a warm output silent until idle.
    func failOpen() {
        clock.hold()
        describeHeard()
        updateBuffering()
        if !paused {
            graph.setSilenced(true)
            if graph.engine.isRunning { stopOutputWhenIdle(after: prepareIdleAfter) }
        }
    }

    func resume() {
        paused = false
        pauseToken += 1
        if heard != nil { cancelIdleStop() }
        graph.setPaused(false)
        if heard != nil, !graph.engine.isRunning {
            // The output stopped while paused, idle or interrupted and took the player's schedule with it, so it is
            // remade from where the sound stopped.
            seek(to: clock.position(), session: session)
            // Awake while bytes not yet fetched arrive, as `play` does.
            _ = graph.start()
        } else if !scheduled.isEmpty, !playerRunning {
            startPlayer()
        } else if heard != nil {
            if scheduled.isEmpty, playerRunning {
                resetPlayer()
                clock.hold()
            } else if skippedFrom == nil, let following = scheduled.first, following.track !== heard {
                crossed(into: following.track, first: following.first)
            }
            pinClock()
            fill()
        }
        updateBuffering()
    }

    func stop(session: UInt64, output: AudioPlayer.OutputHold = .drain) {
        self.session = session
        pauseToken += 1
        clear()
        clock.pin(0, since: nil)
        describeHeard()
        updateBuffering()
        switch output {
        case .changingSong: break
        case .waitingForMusic: stopOutputWhenIdle()
        case .drain: stopOutputWhenIdle(after: graph.drainDelay)
        }
    }

    func setLevel(_ level: Float) {
        graph.setLevel(level)
    }

    func setEqualiser(enabled: Bool, gains: [Float]) {
        graph.setEqualiser(enabled: enabled, gains: gains)
    }

    func setStereo(crossfeed: Float, widen: Bool, mono: Bool, balance: Float) {
        graph.setStereo(crossfeed: crossfeed, widen: widen, mono: mono, balance: balance)
    }

    /// Between two speeds other than 1x the change is live; to or from 1x the output is reconnected, so the sound
    /// carries on from where it was, as after a device change. Paused, `resume` does that.
    func setSpeed(_ speed: Double) {
        clock.setSpeed(speed)
        if graph.setSpeed(speed) { carryOnRewired() }
    }

    /// Live between presets, on or off rewires as a speed to or from 1x does
    func setReverb(_ preset: AVAudioUnitReverbPreset?) {
        if graph.setReverb(preset) { carryOnRewired() }
    }

    /// Always live, as it never rewires
    func setReverbMix(_ mix: Float) {
        graph.setReverbMix(mix)
    }

    private func carryOnRewired() {
        // The rewiring stopped the output, whose flushed schedule mustn't count as played.
        stopOutput()
        guard heard != nil, !paused else { return }
        seek(to: clock.position(), session: session)
    }

    /// Nil until the item's header is read, or once it's gone
    func playingFormat(of id: String) -> PlayingFormat? {
        // Heard, or next while a gapless join or blend hands over
        guard let track = [heard, producing, next].compactMap({ $0 }).first(where: { $0.item.id == id }), let decoder = track.decoder else {
            return nil
        }
        // A track held means `play` already made the graph
        let outputRate = graph.engine.outputNode.outputFormat(forBus: 0).sampleRate
        return PlayingFormat(
            sampleRate: decoder.sampleRate, channels: decoder.channelCount, bitDepth: track.source?.format?.bitDepth,
            fromCopy: track.loader.playsCopy, gain: normalise.map { Self.normalised(track.loudnessGain, by: $0) },
            outputRate: outputRate > 0 ? outputRate : nil
        )
    }

    func cacheSize() -> Int64 {
        cache.size()
    }

    func clearCache() {
        cache.clear()
    }

    @concurrent
    nonisolated func cachedRecords(prefix: String) async -> [Data] {
        if let records = cacheIndex.records(prefix: prefix) {
            return records
        }
        return await isolatedCachedRecords(prefix: prefix)
    }

    private func isolatedCachedRecords(prefix: String) -> [Data] {
        cache.records(prefix: prefix)
    }

    /// Updates the index straight away so a nonisolated lookup never sees a dropped copy
    nonisolated func removeCachedCopy(_ key: String) {
        cacheIndex.remove(AudioCache.safeName(key))
        send { $0.cache.remove(key) }
    }

    /// For after a media services reset, when the old graph no longer reaches the device. Drops anything playing; the
    /// mute, sound settings and speed carry over.
    func rebuildGraph() {
        clear()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        let old = graph
        old.engine.stop()
        graph = makeGraph()
        graph.adoptSettings(of: old)
    }

    func shutDown() {
        cancelIdleStop()
        beatPrepareTask?.cancel()
        beatPrepareTask = nil
        beatPreparationPending = false
        clear()
        for warm in [warmed, guessed] { warm?.task.cancel() }
        warmed = nil
        guessed = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        graph.engine.stop()
        events.finish()
    }

    // MARK: Output

    /// A device change stops the engine, so it reconnects at the new format and carries on.
    private func observeOutputChanges() {
        guard observers.isEmpty else { return }
        observers = [
            NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: graph.engine, queue: nil
            ) { [weak self] _ in
                self?.send { $0.outputChanged() }
            },
        ]
        #if os(iOS)
        // Straight to the engine's queue, not through the main actor's, so the pause lands before, or close
        // behind, a device change restarting the sound on the speaker.
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), queue: nil
        ) { [weak self] notification in
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init)
            guard reason == .oldDeviceUnavailable else { return }
            self?.send { $0.unplugged() }
        })
        #endif
    }

    /// Ahead of the controller, whose own pause still follows with the toast.
    func unplugged() {
        guard pauseOnUnplug, !paused, heard != nil else { return }
        pause()
        // Silent at once, as the pause's fade would play through the speaker
        graph.resetSound(dropping: true)
    }

    private func outputChanged() {
        graph.connectOutput()
        guard heard != nil else { return }
        seek(to: clock.position(), session: session)
    }

    private func cancelIdleStop() {
        idleStop?.cancel()
        idleStop = nil
    }

    func stopOutputWhenIdle(after delay: DispatchTimeInterval? = nil) {
        cancelIdleStop()
        guard graph.engine.isRunning else {
            if heard == nil { releaseIdleModels() }
            return
        }
        // A fresh schedule cancels this at source so a quick skip leaves no wake behind
        let timer = DispatchSource.makeTimerSource(queue: queue)
        idleStop = timer
        let pauseToken = pauseToken
        timer.setEventHandler { [weak self] in
            self?.assumeIsolated { engine in
                engine.cancelIdleStop()
                guard engine.heard == nil || (engine.paused && engine.pauseToken == pauseToken) else { return }
                engine.stopOutput()
                if engine.heard == nil { engine.releaseIdleModels() }
            }
        }
        let wait = delay ?? Self.idleAfter
        let leeway: DispatchTimeInterval = Self.seconds(of: wait) >= 5 ? .seconds(1) : .milliseconds(20)
        timer.schedule(deadline: .now() + wait, leeway: leeway)
        timer.activate()
    }

    private static func seconds(of interval: DispatchTimeInterval) -> Double {
        switch interval {
        case .seconds(let n): Double(n)
        case .milliseconds(let n): Double(n) / 1_000
        case .microseconds(let n): Double(n) / 1_000_000
        case .nanoseconds(let n): Double(n) / 1_000_000_000
        case .never: .infinity
        @unknown default: 0
        }
    }

    private func releaseIdleModels() {
        guard beatTracker != nil || singingReader != nil else { return }
        let stoppedAt = ContinuousClock.now
        let (tracker, reader) = (beatTracker, singingReader)
        Task.detached(priority: .utility) {
            if let tracker { await tracker.evict(ifIdleSince: stoppedAt) }
            if let reader { await reader.evict(ifIdleSince: stoppedAt) }
        }
    }

    /// The stop reports the whole schedule as played, so its completions are ignored.
    private func stopOutput(unlessInterrupted: Bool = false) {
        generation += 1
        playerRunning = false
        clock.hold()
        bufferPool.removeAll()
        // iOS wakes the app after a call only for an output it stopped itself
        if !unlessInterrupted || graph.engine.isRunning { graph.engine.stop() }
    }
}
