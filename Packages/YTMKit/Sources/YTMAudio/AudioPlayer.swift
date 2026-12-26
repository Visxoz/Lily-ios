import AVFoundation

/// Every call returns at once; the work happens on the engine's own queue, in the order called.
@MainActor public final class AudioPlayer {
    /// The most silence cut from either side of a blend, so a quiet passage or a hidden track is not taken for the end.
    nonisolated static let silenceTrimSeconds = 4.0
    /// The shortest A-B loop `setLoop` takes
    public nonisolated static let shortestLoop = 2.0

    /// For one consumer. Events of an item replaced by `play` or `stop` never arrive after the call.
    public let events: AsyncStream<AudioEvent>
    public private(set) var isPlaying = false

    nonisolated package static let progressInterval = Duration.seconds(1)
    /// A seek can move the next progress update back by a buffer
    nonisolated package static func progressWindow(at speed: Double) -> Duration {
        progressInterval + .seconds(PlaybackEngine.bufferSeconds / max(speed, 0.1))
    }

    /// The engine is already awake to refill the player
    package var onProgress: (@MainActor @Sendable (String) -> Void)? {
        didSet {
            if onProgress == nil {
                engine.send { $0.progress = nil }
            } else if oldValue == nil {
                engine.send { [weak self] engine in
                    engine.progress = PlaybackEngine.Progress { [weak self] session, id in
                        DispatchQueue.main.async { [weak self] in
                            guard let self, session == self.session, id == currentID, isPlaying else { return }
                            onProgress?(id)
                        }
                    }
                }
            }
        }
    }

    public var equaliser: (enabled: Bool, gains: [Float]) = (false, Array(repeating: 0, count: EqualiserBands.frequencies.count)) {
        didSet {
            guard equaliser.enabled != oldValue.enabled || equaliser.gains != oldValue.gains else { return }
            let (enabled, gains) = equaliser
            engine.send { $0.graph.setEqualiser(enabled: enabled, gains: gains) }
        }
    }

    /// For headphones, G is the share of each side's lows fed into the other, as from speakers, 0 is off
    public var crossfeed: Float = 0 {
        didSet {
            guard crossfeed != oldValue else { return }
            sendStereo()
        }
    }

    /// Each side's highs pushed further out, for a wider sound
    public var widen = false {
        didSet {
            guard widen != oldValue else { return }
            sendStereo()
        }
    }

    /// Both sides in each ear
    public var mono = false {
        didSet {
            guard mono != oldValue else { return }
            sendStereo()
        }
    }

    /// From -1, the left side alone, to 1, the right, clamped to that
    public var balance: Float = 0 {
        didSet {
            guard balance != oldValue else { return }
            sendStereo()
        }
    }

    /// Silences the app's own output, the level otherwise is the system volume's alone
    public var isMuted = false {
        didSet {
            guard isMuted != oldValue else { return }
            sendLevel()
        }
    }

    /// From 0 to 1, scales the level for the sleep timer's fade, mute still wins
    public var fade: Float = 1 {
        didSet {
            guard fade != oldValue else { return }
            sendLevel()
        }
    }

    private func sendLevel() {
        let level = isMuted ? 0 : fade
        engine.send { $0.graph.setLevel(level) }
    }

    /// Keeps the pitch, and positions, lengths and fades stay in song time
    public var speed = 1.0 {
        didSet {
            guard speed != oldValue else { return }
            let speed = speed
            engine.send { $0.setSpeed(speed) }
        }
    }

    /// Nil for none, seeks and skips cut its tail
    public var reverb: AVAudioUnitReverbPreset? {
        didSet {
            guard reverb != oldValue else { return }
            let reverb = reverb
            engine.send { $0.setReverb(reverb) }
        }
    }

    /// How much of the reverb's space is heard, 0 dry to 1, with 0.5 the space's own level, clamped to that
    public var reverbMix: Float = 0.5 {
        didSet {
            guard reverbMix != oldValue else { return }
            let mix = reverbMix
            engine.send { $0.graph.setReverbMix(mix) }
        }
    }

    /// The level items are normalised to, 1 for YouTube's reference loudness, 0.5 for 6 dB under, nil plays them as is
    /// Boosts cap at 6 dB, a limiter keeps peaks under -1 dBFS, and a change reaches the playing item after the seconds already scheduled
    public var normalise: Float? = 1 {
        didSet {
            guard normalise != oldValue else { return }
            let normalise = normalise
            engine.send { $0.normalise = normalise }
        }
    }

    /// The engine pauses as the device playing goes away, straight from the system's notice, ahead of the controller
    public var pauseOnUnplug = true {
        didSet {
            guard pauseOnUnplug != oldValue else { return }
            let on = pauseOnUnplug
            engine.send { $0.pauseOnUnplug = on }
        }
    }

    /// Cuts silence at each item's edges, positions stay in song time so lyrics keep in step
    public var skipSilence = false {
        didSet {
            guard skipSilence != oldValue else { return }
            let on = skipSilence
            engine.send { $0.skipSilence = on }
        }
    }

    public typealias ModelFiles = (beats: URL?, events: URL?, vocals: URL?)

    public var automixModels: ModelFiles = (nil, nil, nil) {
        didSet {
            let files = automixModels
            guard files != oldValue else { return }
            engine.send { $0.useAutomixModels(files, replacing: oldValue) }
        }
    }

    /// Sends `automix` events, the state as it is first, for while a view shows them
    public var reportsAutomix = false {
        didSet {
            guard reportsAutomix != oldValue else { return }
            let on = reportsAutomix
            engine.send { $0.reportsAutomix = on }
        }
    }

    /// iOS 27 can restrict the Neural Engine while the screen is locked.
    public func setAutomixInBackground(_ background: Bool) {
        engine.send { $0.setAutomixInBackground(background) }
    }

    /// The cache's cap, a lower one trims at once, sparing files being read
    public var cacheLimitBytes: Int64 {
        didSet {
            guard cacheLimitBytes != oldValue else { return }
            let bytes = cacheLimitBytes
            engine.send { $0.cache.setLimit(bytes) }
        }
    }

    private let continuation: AsyncStream<AudioEvent>.Continuation
    private nonisolated let engine: PlaybackEngine
    /// Shared with `AudioDownloader` so playback and downloads pool googlevideo connections
    nonisolated let source: any ByteSource
    private var relay: Task<Void, Never>?
    /// Counts `play` and `stop` calls, so events of what they replaced are dropped.
    private var session: UInt64 = 0
    private var currentID: String?

    /// `proxy` sets up the session at the first download, off the main actor.
    public convenience init(proxy: @escaping @Sendable (URLSessionConfiguration) -> Void) {
        // Unbounded until the saved settings set the cap, so a launch never trims to the default.
        let cache = AudioCache.Location(directory: AudioCache.defaultDirectory, limit: .max)
        self.init(output: .device, source: HTTPByteSource(proxy: proxy), cache: cache)
    }

    init(output: PlaybackEngine.Output, source: any ByteSource, cache: AudioCache.Location) {
        self.source = source
        cacheLimitBytes = cache.limit
        (events, continuation) = AsyncStream.makeStream(of: AudioEvent.self)
        let (stamped, sink) = AsyncStream.makeStream(of: PlaybackEngine.Stamped.self)
        engine = PlaybackEngine(output: output, source: source, cache: cache, events: sink)
        // Made now, on the engine's queue, so stale parts go before the first song's download
        engine.send { _ = $0.cache }
        // Warm AudioToolbox's Opus plug-in on a dispatch queue so blocking plug-in load stays off the cooperative pool
        DispatchQueue.global(qos: .utility).async {
            PacketDecoder.warmOpus()
        }
        relay = Task { [weak self] in
            for await event in stamped {
                self?.deliver(event)
            }
        }
    }

    deinit {
        relay?.cancel()
        engine.send { $0.shutDown() }
    }

    /// Wakes the output early while a stream resolves
    public func prepare() {
        engine.send { $0.prepare() }
    }

    /// `blending` blends from the sounding item if this is ready soon at its rate, `echoing` echoes it out under
    /// this one as Automix does, where a plain blend crossfades
    public func play(_ item: AudioItem, from seconds: Double = 0, paused: Bool = false, blending: Bool = false, echoing: Bool = false) {
        session += 1
        currentID = item.id
        isPlaying = !paused
        let session = session
        engine.send { $0.play(item, from: seconds, paused: paused, blending: blending, echoing: echoing, session: session) }
    }

    /// Replaces any item queued before; nil clears it. Its download starts now.
    public func setNext(_ item: AudioItem?, _ transition: Transition, sung: Sung) {
        let session = session
        engine.send { $0.setNext(item, transition, sung: sung, session: session) }
    }

    /// Updates where the current and next songs are sung so an unstarted Automix blend can replan
    package func updateNextSung(_ sung: Sung) {
        let session = session
        engine.send { $0.updateNextSung(sung, session: session) }
    }

    /// Fetches an item's start for a quicker skip, keeping the last one and the last `guess`
    public func warm(_ item: AudioItem, guess: Bool) {
        engine.send { $0.warm(item, guess: guess) }
    }

    public func pause() {
        isPlaying = false
        engine.send { $0.pause() }
    }

    public func resume() {
        guard currentID != nil else { return }
        isPlaying = true
        engine.send { $0.resume() }
    }

    public func stop() {
        stop(output: .drain)
    }

    package enum OutputHold: Sendable {
        case changingSong, waitingForMusic, drain
    }

    package func stop(output: OutputHold) {
        session += 1
        currentID = nil
        isPlaying = false
        let session = session
        engine.send { $0.stop(session: session, output: output) }
    }

    /// For a media services reset, which takes the old graph with it. Mute, sound settings and speed carry over.
    public func rebuild() {
        stop()
        engine.send { $0.rebuildGraph() }
    }

    /// Blending blends from where it plays as a skip does, where it can
    public func seek(to seconds: Double, blending: Bool = false) {
        let session = session
        engine.send { $0.seek(to: seconds, blending: blending, session: session) }
    }

    /// Laps `span` of the item playing, in song seconds, holding off the next, nil plays on. `play` drops it, and one
    /// shorter than `shortestLoop` is ignored
    public func setLoop(_ span: ClosedRange<Double>?) {
        let session = session
        engine.send { $0.setLoop(span, session: session) }
    }

    /// Of the sound heard; cheap enough to read every frame.
    public var currentTime: Double { engine.clock.position() }

    /// Exact once the file is complete; before that, as its container states.
    public var duration: Double? { engine.clock.duration }

    /// From 0 to 1; cheap enough to read every frame.
    public var bufferedFraction: Double { engine.clock.buffered }

    public var cacheSizeBytes: Int64 {
        get async { await engine.cacheSize() }
    }

    /// Of the item `play` or `setNext` was given with `id`, nil before its header's read or once it's gone
    public func playingFormat(of id: String) async -> PlayingFormat? {
        await engine.playingFormat(of: id)
    }

    public func clearCache() async {
        await engine.clearCache()
    }

    /// Records of whole cached files whose keys start with `prefix`
    @concurrent
    public func cachedRecords(prefix: String) async -> [Data] {
        await engine.cachedRecords(prefix: prefix)
    }

    /// Drops the copy kept under key, as one that failed to play, before anything called after
    public func removeCachedCopy(_ key: String) {
        engine.removeCachedCopy(key)
    }

    public func removeLosslessCopies() {
        engine.send { $0.cache.removeLossless() }
    }

    private func sendStereo() {
        let (crossfeed, widen, mono, balance) = (crossfeed, widen, mono, balance)
        engine.send { $0.graph.setStereo(crossfeed: crossfeed, widen: widen, mono: mono, balance: balance) }
    }

    private func deliver(_ stamped: PlaybackEngine.Stamped) {
        guard stamped.session == session else { return }
        switch stamped.event {
        case .advanced(let id):
            currentID = id
        case .finished:
            currentID = nil
            isPlaying = false
        case .failed(let id, _, _) where id == currentID, .dropped(let id) where id == currentID,
             .outputFailed(let id) where id == currentID:
            currentID = nil
            isPlaying = false
        default:
            break
        }
        continuation.yield(stamped.event)
    }
}
