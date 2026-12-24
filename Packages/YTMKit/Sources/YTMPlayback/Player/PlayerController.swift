import CoreGraphics
import Foundation
import Observation
import os
import YTMAudio
import YTMCore

/// Cached in-memory lyrics alongside the pick they were fetched for
struct CachedLyrics: Equatable, Sendable {
    let lyrics: Lyrics?
    let picked: LyricsPick
}

/// In-flight next-song lyrics prefetch, joined by `loadLyrics` on skip when the pick matches
struct PrefetchedLyrics: Sendable {
    let token: UInt64
    let picked: LyricsPick
    let task: Task<Result<LyricsFetchOutcome, any Error>, Never>

    var isCancelled: Bool { task.isCancelled }
}

/// The playing song's 3:4 moving art, a Canvas or its album's cover: its first frame, shown until the clip draws, and
/// the clip once on the phone. Named as its source, which another song may share.
public struct MotionClip: Sendable {
    public let id: String
    public let file: URL?
    public let frame: CGImage
}

/// Call `start()` once at launch. A result that arrives after the player has moved on is dropped. The position is
/// never observed: read `currentTime` from a `TimelineView`. Everything else that changes is observable.
@MainActor @Observable public final class PlayerController {
    /// Plenty for gapless, scrobbling and Now Playing, and light for hours with the screen off
    nonisolated static let tick = AudioPlayer.progressInterval
    static let maxConsecutiveFailures = 3

    /// Change it through the player's methods.
    public internal(set) var queue = Queue<Track>()
    /// The song shown, also while it loads, once stopped and when restored.
    public internal(set) var current: Track? {
        didSet {
            let next = current?.id
            guard currentID != next else { return }
            let previous = currentID
            currentID = next
            currentSlots.notify(previous, next)
        }
    }
    @ObservationIgnored private var currentID: String?
    @ObservationIgnored private let currentSlots = StripedObservation()

    /// A row needs its own playing mark, not every change to the song on screen.
    public func isCurrent(_ id: String) -> Bool {
        currentSlots.observe(id)
        return currentID == id
    }

    /// The song's 3:4 moving art once its first frame is had, so Now Playing opens laid out for it.
    public internal(set) var motionClip: MotionClip?
    /// Whether the player means to play, through loading and stalls: the play button.
    public internal(set) var isPlaying = false {
        didSet {
            guard isPlaying != oldValue else { return }
            updateTicking()
            scheduleSleep()
            watchLossless()
        }
    }
    /// Loading the song, or stalled waiting on the network while playing.
    public internal(set) var isBuffering = false
    /// The song's length in seconds; 0 until known.
    public internal(set) var duration = 0.0
    /// The playing episode's show's own speed, nil while it follows Settings
    public internal(set) var showSpeed: Double?
    /// The speed in force
    public internal(set) var playbackSpeed = 1.0 {
        didSet {
            guard oldValue != playbackSpeed else { return }
            updateTicking()
            if !segments.isEmpty { armSegmentSkip(at: currentTime) }
        }
    }
    /// Bumped each time a song is shown, retries too, so the same one again, as on repeat, is seen
    public internal(set) var presentations = 0
    /// Bumped each time a play is recorded, including Previous restarts, so History never serves a stale copy
    public internal(set) var historyPlays: UInt64 = 0
    /// The playing song's lyrics. They load while `showsLyrics` is set.
    public internal(set) var lyrics = LyricsState.idle
    /// Set while lyrics are on screen, so they load for each song.
    public var showsLyrics = false {
        didSet {
            if showsLyrics, !oldValue { loadLyrics() }
            if !showsLyrics { cancelPrefetchLyrics() }
        }
    }
    /// Lyrics sources and timing set by hand, for every song
    var lyricsPicks = LyricsPicks()
    /// Unset while their file was locked at launch, so a backup leaves them out
    @ObservationIgnored var lyricsPicksLoaded = false
    /// Coalesces rapid timing step taps into one `lyrics.json` write
    @ObservationIgnored let lyricsPicksSaving = Debounce()
    /// Nil until read with Automix on, and while their file is locked
    @ObservationIgnored var automix: AutomixMemory?
    @ObservationIgnored let automixLoader = LockedFileLoader()
    /// A cache, so a minute batches skipped songs into one write, and leaving the app flushes it
    @ObservationIgnored let automixSaving = Debounce(after: .seconds(60))
    /// Split into position and listened revisions so long songs and speed changes never redraw podcast rows
    @ObservationIgnored var episodesStorage = EpisodeMemory()
    var episodePositionsRevision = 0
    var episodeListenedRevision = 0
    /// External assignments (such as backup restore) bump both revisions so podcast rows refresh
    var episodes: EpisodeMemory {
        get { episodesStorage }
        set {
            let old = episodesStorage
            episodesStorage = newValue
            if newValue != old {
                episodePositionsRevision &+= 1
                episodeListenedRevision &+= 1
            }
        }
    }
    /// Unset until `start` reads them, so nothing saves over the file before
    @ObservationIgnored var episodesLoaded = false
    /// Waits while on screen, where iOS lets the app run on
    @ObservationIgnored let episodeSaving = Debounce()
    /// Playing ticks since an episode's place was last kept
    @ObservationIgnored var episodeTicks = 0
    /// Most replayed curve and chapters, nil until loaded so none can be told from not yet
    public internal(set) var markers: Markers?
    /// Why they failed, cleared as they're asked again
    public internal(set) var markersError: String?
    /// The playing video's parts SponsorBlock says to skip, empty for none
    public internal(set) var segments: [SkipSegment] = []
    /// How the account rated the song playing; `.none` signed out.
    public internal(set) var rating = Rating.none {
        didSet { nowPlaying?.setRating(rating, enabled: signedIn) }
    }
    /// Nil while the song loads.
    public internal(set) var stream: ResolvedStream?
    /// By item, the client a refused URL's refresh swapped in, as `stream` keeps the first one's
    var refreshedClients: [String: String?] = [:]
    /// Whether the account plays Premium streams, as found so far.
    public internal(set) var premiumStatus = PremiumStatus.unknown
    /// Bumped when the account's library changes from here, so the app can load cached library pages afresh.
    public internal(set) var libraryRevision = 0
    /// The last seek, so views that pull `currentTime` only while playing still catch one made while paused.
    public internal(set) var lastSeek = Seek(count: 0, to: 0)
    /// Never kept between launches.
    public internal(set) var sleepTimer: SleepTimer?
    /// The device playing, nil in tests
    public internal(set) var output: OutputDevice?
    public internal(set) var automixModels = AutomixModels()
    public internal(set) var modelProgress: Double?
    /// The Cast device playing in the phone's place, nil while the phone plays
    public internal(set) var casting: Casting?
    /// The A-B loop's edges on the current song, set one at a time, it laps once it has an end
    public internal(set) var loopStart: Double?
    public internal(set) var loopEnd: Double?
    public internal(set) var jam: Jam?
    @ObservationIgnored var jamLink: JamLink?
    @ObservationIgnored var jamGuest: JamGuest?
    @ObservationIgnored var castLink: CastLink?
    @ObservationIgnored var castOpening: Task<Void, Never>?
    /// Low Power Mode or a hot phone, only ever set with the system hooked up
    public internal(set) var savingPower = false {
        didSet { powerChanged(lifted: oldValue && !savingPower) }
    }
    /// Reduce Motion enabled, turns off animated art so no motion clips are fetched
    var reduceMotion = false {
        didSet { if reduceMotion != oldValue { powerChanged() } }
    }

    /// Messages for the user. One consumer, which must live as long as the player: cancelling the loop that reads
    /// it ends the stream for good.
    public nonisolated let toasts: AsyncStream<String>
    /// Each part skipped, one consumer as for toasts
    public nonisolated let segmentSkips: AsyncStream<SkippedSegment>

    /// Where the song has got to, in seconds. Cheap; not observed.
    public var currentTime: Double {
        // Until it sounds the engine's clock may still be the last song's
        if let castLink { return castLink.now }
        return playback.started ? audio.currentTime : playback.heldPosition
    }

    /// How far the song has downloaded from where it plays, from 0 to 1. Not observed, so pull it as `currentTime` is.
    public var bufferedFraction: Double {
        playback.itemID != nil ? audio.bufferedFraction : 0
    }

    // MARK: Collaborators

    @ObservationIgnored let music: any MusicService
    @ObservationIgnored let settings: SettingsStore
    @ObservationIgnored let history: LocalHistory
    @ObservationIgnored let audio: any AudioOutput
    @ObservationIgnored let store: FileStore
    @ObservationIgnored let chooser: StreamChooser
    @ObservationIgnored let recorder: PlayRecorder
    @ObservationIgnored let lyricsDiskCache: LyricsCache
    @ObservationIgnored let songVersionsFile: URL
    public let downloads: Downloads
    public let replay: ReplayStore
    @ObservationIgnored var nowPlaying: NowPlayingCenter?
    @ObservationIgnored private var audioSession: AudioSessionController?
    @ObservationIgnored private let toastSink: AsyncStream<String>.Continuation
    @ObservationIgnored let segmentSkipSink: AsyncStream<SkippedSegment>.Continuation

    // MARK: State, never observed

    @ObservationIgnored var playback = PlaybackState()
    @ObservationIgnored var gapless = GaplessScheduler()
    @ObservationIgnored var prefetcher = StreamPrefetcher()
    @ObservationIgnored var smart = SmartShuffle()
    @ObservationIgnored var songVersions = SongVersionSwapper()
    @ObservationIgnored let songVersionsSaving = Debounce(after: .seconds(5))
    /// Nil until `start` reads them, and while their file is locked
    @ObservationIgnored var versionPicks: VersionPicks?
    @ObservationIgnored var heard = HeardSongs()
    @ObservationIgnored var signedIn = false {
        didSet { if signedIn != oldValue { nowPlaying?.setRating(rating, enabled: signedIn) } }
    }
    /// The settings last put into effect, to tell what a change changed.
    @ObservationIgnored var applied: Settings?
    /// Quality of streams kept ahead, which the network changes as well as settings
    @ObservationIgnored var qualityInForce = AudioQuality.high
    @ObservationIgnored var losslessInForce = false
    @ObservationIgnored let sessionSaving = Debounce()
    @ObservationIgnored var lastWrittenSession: SessionSignature?
    /// Queue window already written to `session.json`, so track advances only update tiny `session-state.json`
    @ObservationIgnored var lastWrittenSessionQueue: (batch: UUID, signature: SessionQueueSignature)?
    /// The song whose lyrics are shown or loading.
    @ObservationIgnored var lyricsFor: String?
    /// Monotonic generation passed into `LyricsCache` writes and removals so out-of-order tasks never clobber newer ones
    @ObservationIgnored var lyricsDiskGeneration: UInt64 = 0
    @ObservationIgnored var lyricsAheadSerial: UInt64 = 0
    /// Nil lyrics for songs without any, failures are never kept
    @ObservationIgnored var lyricsCache = LRUCache<String, CachedLyrics>(limit: lyricsCacheLimit)
    static let lyricsCacheLimit = 64
    /// Songs whose lyrics are being fetched ahead, tracked so stale prefetches cancel or join on skip
    @ObservationIgnored var lyricsAhead: [String: PrefetchedLyrics] = [:]
    /// The song whose markers are shown or loading
    @ObservationIgnored var markersFor: String?
    /// Failures are never kept
    @ObservationIgnored var markersCache = LRUCache<String, Markers>(limit: markersCacheLimit)
    static let markersCacheLimit = 64
    /// Track waiting for first sound before its markers load
    @ObservationIgnored var deferredMarkers: String?
    /// Track whose rating lookup waited on a connection
    @ObservationIgnored var deferredRating: String?
    /// Whether Now Playing is currently visible on screen
    @ObservationIgnored var nowPlayingVisible = false
    /// Generation that already fired its deferred autoplay radio, so `onTick` asks at most once per play
    @ObservationIgnored var autoplayTriedGeneration: UInt64?
    /// Seed whose autoplay radio returned zero new tracks, so Next tap doesn't ask again
    @ObservationIgnored var exhaustedAutoplaySeed: String?
    /// A queue removal's Undo, which autoplay and Smart Shuffle wait out rather than refuse it
    @ObservationIgnored var undoHold: (revision: Int, until: ContinuousClock.Instant)? {
        didSet { if undoHold != nil, playback.stalled { updateTicking() } }
    }
    @ObservationIgnored var skipping = SegmentSkipping()
    @ObservationIgnored let segmentSaving = Debounce()
    /// Bumped as the song changes or is rated, so a stale rating isn't shown.
    @ObservationIgnored var ratingGeneration: UInt64 = 0
    /// The latest rating sent, which the next waits on while Last.fm loves are on
    @ObservationIgnored var lastRating: Task<(any Error)?, Never>?
    /// Unlikes waiting out the app's Undo, by video ID, so rating the song again settles them
    @ObservationIgnored public var heldUnlikes: [String: UUID] = [:]
    /// The song last chosen by hand, which a dislike found later never skips
    @ObservationIgnored var pickedId: String?
    /// Block AI music's failed loads in a row
    @ObservationIgnored var aiArtistsFailures = 0
    /// Block AI music's next load, nil while off or loading
    @ObservationIgnored var aiArtistsDue: ContinuousClock.Instant?
    /// Set as Block AI music goes on, loads and retries purge until a fresh list
    @ObservationIgnored var aiArtistsPurgeOwed = false
    /// AI label lookups by song, with the IDs a positive answer blocks, the song and any video it stands in for
    @ObservationIgnored var aiTagLookups: [String: (task: Task<Void, Never>, ids: Set<String>)] = [:]
    /// Songs YouTube doesn't label AI, failures are never kept
    @ObservationIgnored var aiUntagged = LRUCache<String, Void>(limit: aiUntaggedLimit)
    static let aiUntaggedLimit = 512
    @ObservationIgnored private var itemSerial: UInt64 = 0
    @ObservationIgnored private var hasStarted = false

    // MARK: Tasks, cancelled on replacement and with the player

    @ObservationIgnored var listening: [Task<Void, Never>] = []
    @ObservationIgnored private var ticking: Task<Void, Never>?
    /// The playing song's stream being resolved.
    @ObservationIgnored var resolving: Task<Void, Never>?
    /// The next song's stream being resolved to queue it in the engine.
    @ObservationIgnored var queueing: Task<Void, Never>?
    /// A radio carrying the queue on: the one after a song a radio started from, or one queued as the last starts.
    @ObservationIgnored var extending: Task<Void, Never>?
    /// A radio fetched once the queue has played out, to move on to.
    @ObservationIgnored var autoplay: Task<Void, Never>?
    /// A Smart Shuffle recommendation radio, cancelled when the queue changes or Smart Shuffle turns off
    @ObservationIgnored var smartShuffleTask: Task<Void, Never>?
    /// The autoplay radio seed and its entries once landed, dropped with them should the seed be disliked or blocked
    /// before playback reaches them
    @ObservationIgnored var autoplayed: (seed: String, entries: Range<Int>?)?
    /// What a page or card asked to play, while its tracks load.
    @ObservationIgnored var pendingPlay: Task<Void, Never>?
    /// The rest of a long playlist being added after its first batch started.
    @ObservationIgnored var continuing: Task<Void, Never>?
    @ObservationIgnored var lyricsLoad: Task<Void, Never>?
    @ObservationIgnored var markersLoad: Task<Void, Never>?
    @ObservationIgnored var ratingLoad: Task<Void, Never>?
    /// Before reopening a dropped song, or between network checks once stopped
    @ObservationIgnored var reopenWait: Task<Void, Never>?
    /// Gives up on a lossless copy that keeps the listener waiting
    @ObservationIgnored var losslessWatch: LosslessWatch?
    /// Tells Monochrome its host is fine once a lossless song has played a good while, not only at its end
    @ObservationIgnored var losslessHealthy: Task<Void, Never>?
    /// A timed sleep's wait.
    @ObservationIgnored var sleepWait: Task<Void, Never>?
    /// Block AI music's list being read or fetched
    @ObservationIgnored var aiArtistsLoad: Task<Void, Never>?
    /// Tap-time network work held until first sound or its fallback so the stream gets the wire
    struct DeferredStart {
        let generation: UInt64
        let track: Track
        var wantsLyrics: Bool
        var radioSeed: String?
    }

    @ObservationIgnored var deferredStart: DeferredStart?
    /// Rating generation whose load waits for first sound, kept apart so a restart of the same song still owes it
    @ObservationIgnored var owedRating: UInt64?
    @ObservationIgnored var afterStartDelay = Duration.milliseconds(300)
    /// Settle delays before speculative prefetch, page-guess warming and markers loads, set to `.zero` in tests
    @ObservationIgnored var prefetchDelay = Duration.seconds(4)
    @ObservationIgnored var guessDelay = Duration.milliseconds(2500)
    @ObservationIgnored var markersDelay = Duration.milliseconds(1500)
    /// Pending next-track prefetch waiting out `prefetchDelay`
    @ObservationIgnored var prefetchPending: (id: String, task: Task<Void, Never>)?
    /// True when a pending prefetch was cancelled by a pause so resuming can arm it again
    @ObservationIgnored var prefetchDeferredOnPause = false
    /// Saved queue and position while Replay's top-song soundtrack is playing
    var storySoundtrack: StorySoundtrack? {
        didSet { recorder.suspended = isPlayingStorySoundtrack }
    }
    /// Temporary mute state while Replay is open, nil follows Settings
    var storySoundtrackMuteOverride: Bool?
    /// Next-track artwork prefetch, cancelled on skip
    @ObservationIgnored var artworkPrefetch: (url: String, task: Task<Void, Never>)?
    /// Dwell timer before resolving a page's likely tap
    @ObservationIgnored var guessing: Task<Void, Never>?
    /// The player script can wait for Wi-Fi unless playback needs it first
    @ObservationIgnored var deferredPremium = false
    /// Pending video-to-song version lookup
    @ObservationIgnored var versionLookup: Task<Void, Never>?
    @ObservationIgnored var versionLookupID: String?
    @ObservationIgnored var versionLookupGeneration: UInt64 = 0
    /// Fallback timer for `deferredStart` when a stream takes a while to sound
    @ObservationIgnored var afterStart: Task<Void, Never>?
    /// Waiting on off-main audio session activation before resuming playback
    @ObservationIgnored var sessionResume: Task<Void, Never>?
    /// The model check, download or removal outlives Settings.
    @ObservationIgnored var modelWork: Task<Void, Never>?

    public convenience init(
        api: YTMusic = .shared, settings: SettingsStore = .shared, history: LocalHistory = .shared, audio: AudioPlayer
    ) {
        self.init(
            music: api, settings: settings, history: history, scrobbling: [ScrobbleService.lastFM, ScrobbleService.listenBrainz],
            lastFM: ScrobbleService.lastFM, audio: audio, store: .shared, system: true
        )
    }

    /// `system` hooks up Now Playing, the remote commands and the audio session; tests leave them out.
    init(
        music: any MusicService, settings: SettingsStore, history: LocalHistory, scrobbling: [any Scrobbling],
        lastFM: any Loving, audio: any AudioOutput, store: FileStore, system: Bool
    ) {
        self.music = music
        self.settings = settings
        self.history = history
        self.audio = audio
        self.store = store
        let cacheDirectory = system
            ? URL.cachesDirectory
            : store.downloads.deletingLastPathComponent().appending(path: "Caches", directoryHint: .isDirectory)
        chooser = StreamChooser(
            music: music, recheckFile: cacheDirectory.appending(path: "premium-check.json", directoryHint: .notDirectory)
        )
        lyricsDiskCache = LyricsCache(directory: cacheDirectory.appending(path: "lyrics", directoryHint: .isDirectory))
        songVersionsFile = cacheDirectory.appending(path: "song-versions.json", directoryHint: .notDirectory)
        replay = ReplayStore(store: store)
        recorder = PlayRecorder(history: history, replay: replay, settings: settings, music: music, scrobbling: scrobbling, lastFM: lastFM)
        (toasts, toastSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(4))
        (segmentSkips, segmentSkipSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        downloads = Downloads(
            music: music, chooser: chooser, settings: settings, history: history, store: store, toasts: toastSink, playAudio: audio
        )
        downloads.lyrics.player = self
        recorder.onRecord = { [weak self] in self?.historyPlays &+= 1 }
        if system {
            nowPlaying = NowPlayingCenter(player: self)
            audioSession = AudioSessionController(player: self)
        }
        listening = [
            Task { [weak self, events = audio.events] in
                for await event in events {
                    self?.handle(event)
                }
            },
        ] + scrobbling.map { service in
            Task { [weak self, name = service.name, revoked = service.accessRevoked] in
                for await _ in revoked {
                    self?.say(String(localized: "\(name) no longer allows access. Connect it again in Settings."))
                }
            }
        }
        if system { followPower() }
    }

    isolated deinit {
        audio.onProgress = nil
        for timer in [automixSaving, episodeSaving, lyricsPicksSaving, songVersionsSaving, sessionSaving, segmentSaving] {
            timer.cancel()
        }
        gapless.sung.keep([])
        prefetcher.clear()
        for task in listening + [ticking, resolving, queueing, extending, autoplay, smartShuffleTask, pendingPlay, continuing, lyricsLoad, markersLoad, ratingLoad, reopenWait, sleepWait, aiArtistsLoad, modelWork, afterStart, sessionResume, skipping.timer, prefetchPending?.task, artworkPrefetch?.task, guessing, versionLookup, castOpening, castLink?.listening, castLink?.loading, castLink?.syncing] {
            task?.cancel()
        }
        for ahead in lyricsAhead.values { ahead.task.cancel() }
        for lookup in aiTagLookups.values { lookup.task.cancel() }
        for task in skipping.asking.values { task.cancel() }
        toastSink.finish()
        segmentSkipSink.finish()
    }

    /// Shows the last launch's song, paused. Its network work waits until `launchLoad` returns, so it doesn't compete
    /// with what the launch is waiting on, and downloads wait for `downloadsAfter` too. Later calls do nothing.
    public func start(
        after launchLoad: @escaping @Sendable () async -> Void = {},
        downloadsAfter: @escaping @Sendable () async -> Void = {}
    ) async {
        guard !hasStarted else { return }
        hasStarted = true
        let (history, store, replay) = (history, store, replay)
        async let session = SessionSnapshot.load(from: store)
        async let picks = Self.readLyricsPicks(store)
        async let episodesRead = Self.readEpisodes(store)
        async let segmentsRead: Void = loadSegments()
        async let versionsRead: Void = loadVersionPicks()
        async let songVersionsRead: Void = loadSongVersions()
        async let recheckAt = StreamChooser.readRecheck(from: chooser.recheckFile)
        async let historyRead: Void = history.load()
        // Megabytes nothing at launch waits on
        Task { await replay.load() }
        await settings.load()
        let automixRead = Task { await loadAutomix() }
        // After the settings, which say what network downloads may use.
        await downloads.load()
        await historyRead
        signedIn = await music.isSignedIn
        chooser.seed(known: settings.value.premiumAccount, none: settings.value.noPremium, recheckAt: await recheckAt)
        premiumStatus = chooser.status
        apply(settings.value)
        followSettings()
        // From the kept copy however old, so the first plays leave them out
        loadAIArtists(asked: false, after: launchLoad)
        if let read = await picks {
            lyricsPicks = read
            lyricsPicksLoaded = true
        }
        if let read = await episodesRead {
            restoreEpisodes(read)
        }
        await segmentsRead
        await versionsRead
        await songVersionsRead
        let restored = restoreSession(await session)
        let rating = ratingGeneration
        Task { [weak self] in
            await launchLoad()
            self?.warmUp(restored, rating: rating)
            await downloadsAfter()
            self?.downloads.release()
        }
        // After the song shows, as only one played needs it
        await automixRead.value
    }

    // MARK: The tick

    private func updateTicking() {
        let active = isPlaying && playback.started && castLink == nil
        // Even at the slowest speed in Settings a buffer lasts just 625 ms
        let followsSound = active && !playback.stalled && playbackSpeed >= 0.8
        if followsSound, audio.onProgress == nil {
            audio.onProgress = { [weak self] id in
                guard let self, isAdvancing, id == playback.itemID else { return }
                onTick()
            }
        } else if !followsSound, audio.onProgress != nil {
            audio.onProgress = nil
        }
        guard active, !followsSound else {
            ticking?.cancel()
            ticking = nil
            return
        }
        guard ticking == nil else { return }
        ticking = Task { [weak self] in
            while true {
                do {
                    try await Task.sleep(for: Self.tick, tolerance: .milliseconds(250))
                } catch {
                    return
                }
                guard let self else { return }
                onTick()
                // Account for the last buffer, then only wall-clock work needs a tick
                if !Task.isCancelled, playback.stalled, jamGuest == nil, undoHold == nil, !recorder.hasWatchTime {
                    ticking = nil
                    return
                }
            }
        }
    }

    func onTick() {
        syncPremiumStatus()
        guard let position = countHeard() else { return }
        if let jamGuest { checkJamDrift(jamGuest) }
        if let current, EpisodeMemory.keeps(current, length: playback.duration) { keepEpisodeEachMinute() }
        if !isPlayingStorySoundtrack, undoHold != nil, !holdsUndo { undoHoldEnded() }
        updateGapless(at: position)
        extendWithRadioIfEnding(at: position)
        nowPlaying?.keep(elapsed: position, advancing: isAdvancing)
        // Last, as a skip moves the position the rest went by
        armSegmentSkip(at: position)
    }

    /// Widens intermediate watch-time pings when saving battery, in Low Data Mode, off screen, or playing locally
    var coalescesWatchTime: Bool {
        savingPower || downloads.constrained || !downloads.lyrics.onScreen || stream?.url.isFileURL == true
    }

    /// The position heard to, nil before the song sounds
    @discardableResult
    func countHeard() -> Double? {
        guard playback.started else { return nil }
        let position = audio.currentTime
        recorder.heard(
            position: position, length: playback.duration, speed: audio.speed,
            reporting: reportsToYouTube, onScreen: downloads.lyrics.onScreen, coalesceWatch: coalescesWatchTime
        )
        return position
    }

    // MARK: Shared helpers

    /// True when the current network and settings ask for High quality streams
    public var wantsHighQuality: Bool { streamQuality == .high }

    var repeatMode: RepeatMode { jamGuest != nil ? .off : isPlayingStorySoundtrack ? .all : settings.value.repeatMode }

    /// Nothing is loaded for the song shown.
    var isStopped: Bool { !playback.started && !playback.loading }

    var isAdvancing: Bool { isPlaying && playback.started && !playback.stalled }

    func updateBuffering() {
        updateTicking()
        let buffering = playback.loading || (playback.stalled && isPlaying)
        if isBuffering != buffering { isBuffering = buffering }
        watchLossless()
    }

    /// A lossless copy kept loading or stalled this long in all while wanted gives way to YouTube's stream, so a host
    /// that trickles bytes, stall after stall, can't hold it for ever
    static let losslessPatience = Duration.seconds(10)

    struct LosslessWatch {
        /// The play it was shown for, so a resolve or another song never counts against it
        let generation: UInt64
        var waited = Duration.zero
        var since: ContinuousClock.Instant?
        /// The wait began just after the listener's seek into what isn't downloaded yet, so has an allowance of its
        /// own, kept out of `waited`, and giving up on it rests nothing
        var afterSeek = false
        var seekedAt: ContinuousClock.Instant?
        var timer: Task<Void, Never>?
    }

    /// Never paused or offline, where any stream would wait as well
    func watchLossless(seeked: Bool = false) {
        followLosslessHealth()
        guard var watch = losslessWatch else { return }
        guard watch.generation == playback.generation, stream?.isLossless == true else {
            watch.timer?.cancel()
            losslessWatch = nil
            return
        }
        let now = ContinuousClock.now
        if seeked {
            if let since = watch.since, !watch.afterSeek { watch.waited += now - since }
            watch.since = nil
            watch.timer?.cancel()
            watch.timer = nil
            watch.afterSeek = false
            watch.seekedAt = now
        }
        let waiting = isBuffering && isPlaying && downloads.online != false
        guard waiting != (watch.since != nil) else {
            losslessWatch = watch
            return
        }
        if let since = watch.since {
            if !watch.afterSeek { watch.waited += now - since }
            watch.afterSeek = false
            watch.since = nil
            watch.timer?.cancel()
            watch.timer = nil
        } else {
            watch.since = now
            // Only a wait the seek itself began, not a stall long after
            watch.afterSeek = watch.seekedAt.map { now - $0 <= .seconds(2) } ?? false
            watch.seekedAt = nil
            let (generation, afterSeek) = (watch.generation, watch.afterSeek)
            watch.timer = Task { [weak self, left = afterSeek ? Self.losslessPatience : Self.losslessPatience - watch.waited] in
                try? await Task.sleep(for: left)
                guard let self, !Task.isCancelled, losslessWatch?.generation == generation, playback.generation == generation else { return }
                guard isBuffering, isPlaying, downloads.online != false else {
                    // Offline as it fired, so the wait starts again once back
                    losslessWatch?.since = nil
                    losslessWatch?.timer = nil
                    return watchLossless()
                }
                losslessWatch = nil
                losslessFailed(afterSeek ? .cutOff : .stalled, counts: !afterSeek)
            }
        }
        losslessWatch = watch
    }

    /// One timer for 30 s of unbroken playback, which any pause or stall cancels and the next start arms afresh
    private func followLosslessHealth() {
        guard stream?.isLossless == true, isAdvancing else {
            losslessHealthy?.cancel()
            losslessHealthy = nil
            return
        }
        guard losslessHealthy == nil else { return }
        losslessHealthy = Task { [weak self, generation = playback.generation] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled, playback.generation == generation, isAdvancing else { return }
            Monochrome.playedThrough()
        }
    }

    /// `position` is for a seek the engine has yet to carry out.
    func publishPlayback(at position: Double? = nil) {
        nowPlaying?.setPlayback(playing: isPlaying, advancing: isAdvancing, elapsed: position ?? currentTime)
        if jam?.isHost == true { publishJam(at: position ?? currentTime) }
    }

    func clearLoopState() {
        if loopStart != nil { loopStart = nil }
        if loopEnd != nil { loopEnd = nil }
    }

    func say(_ message: String) {
        Logger.playback.info("\(message, privacy: .private)")
        toastSink.yield(message)
    }

    @discardableResult
    func activateAudioSession() -> Task<Bool, Never>? {
        audioSession?.activate(player: self)
    }

    /// Marks the cached output route stale on pause or stop so background resumes re-check the active device
    func markAudioRouteStale() {
        audioSession?.markRouteStale()
    }

    /// A call's end then leaves playback paused.
    func forgetInterruptionResume() {
        audioSession?.forgetResume()
    }

    /// A call's end is due to resume playback
    var awaitsInterruptionResume: Bool { audioSession?.resumesAfterInterruption ?? false }

    /// Only while Pause at zero volume is on
    func watchVolume(_ on: Bool) {
        audioSession?.watchVolume(on, player: self)
    }

    /// Captures the settings and account now, so the work can run again off the main actor. `lossless` false for a
    /// guess, so Monochrome is sent only songs played or up next; `youtube` is a guess's stream for it to better
    func resolver(
        for track: Track, counting: Bool = true, lossless: Bool = true,
        youtube guessed: (@Sendable () async throws -> ResolvedStream)? = nil
    ) -> @Sendable () async throws -> ResolvedStream {
        let (chooser, quality, signedIn) = (chooser, streamQuality, signedIn)
        let (videoId, upload, video) = (track.id, track.isUpload, track.isVideo)
        let wantPremium = signedIn && quality == .high && !video && playback.forceFree != videoId
        let reopening = playback.reopening(videoId)
        // Uploads still get 256 kbps without Premium, while regular songs on a free account reuse any copy
        let premiumCopy = wantPremium && (upload || chooser.status != .notPremium)
        let resolve: @Sendable () async throws -> ResolvedStream = {
            try await chooser.resolve(
                videoId: videoId, wantPremium: wantPremium, signedIn: signedIn, quality: quality, upload: upload, counting: counting,
                reopening: reopening, video: video
            )
        }
        // Uploads play only signed in, so signed out the chooser refuses one before its cached copy could play
        let youtube: @Sendable () async throws -> ResolvedStream = if let guessed { guessed } else if upload && !signedIn { resolve } else {
            cachedFallback(for: videoId, quality: quality, premiumPath: premiumCopy, resolve)
        }
        // Not on the free retry, which follows a lossless copy failing
        guard lossless, losslessWanted, playback.forceFree != videoId else {
            if let reason = losslessSkipped(guess: !lossless) { Monochrome.note(reason, for: videoId) }
            return youtube
        }
        // Asked alongside YouTube, whose stream plays should Monochrome have nothing sure, or not have answered soon after;
        // a song listed without its length, as a shelf's tiles are, waits for YouTube's to be matched against
        return {
            try await withThrowingTaskGroup(of: LosslessRace.self) { group in
                if track.duration != nil { group.addTask { .lossless(await Monochrome.stream(for: track)) } }
                group.addTask { .youtube(try await youtube()) }
                var (stream, found, answered): (ResolvedStream?, Monochrome.Found?, Bool) = (nil, nil, false)
                while let part = try await group.next() {
                    switch part {
                    case .youtube(let resolved):
                        stream = resolved
                        if track.duration == nil {
                            if let timed = Self.timed(track, by: resolved) {
                                group.addTask { .lossless(await Monochrome.stream(for: timed)) }
                            } else {
                                answered = true
                            }
                        }
                        if !answered { group.addTask { try? await Task.sleep(for: Self.losslessGrace); return .late } }
                    case .lossless(let lossless): (found, answered) = (lossless, true)
                    case .late:
                        answered = true
                        Monochrome.note(.late, for: track.id)
                    }
                    guard let stream, answered else { continue }
                    group.cancelAll()
                    guard let found, let duration = stream.duration ?? track.duration.map(Double.init) else { return stream }
                    return ResolvedStream(lossless: found, over: stream, duration: duration)
                }
                throw CancellationError()
            }
        }
    }

    /// How long a song with YouTube's stream ready waits on Monochrome, rather than its whole deadline
    static let losslessGrace = Duration.seconds(2)

    /// `track` with YouTube's own length for one listed without, never Monochrome's, so the match keeps its reference
    nonisolated static func timed(_ track: Track, by stream: ResolvedStream) -> Track? {
        guard track.duration == nil, let length = stream.duration, length > 0, let seconds = Int(exactly: length.rounded()) else { return nil }
        var timed = track
        timed.duration = seconds
        return timed
    }

    private enum LosslessRace: Sendable {
        case youtube(ResolvedStream)
        case lossless(Monochrome.Found?)
        case late
    }

    /// A guess's stream, resolved without asking Monochrome, when Lossless wants it asked now the song's wanted
    func guessedStream(_ prefetched: StreamPrefetcher.Prefetched?) -> (@Sendable () async throws -> ResolvedStream)? {
        guard let prefetched, prefetched.guessed, losslessWanted else { return nil }
        return { prefetched.stream }
    }

    /// The user's file, else a download, plays even online until it fails to play, then the song streams
    func localStream(_ videoId: String) -> StreamPrefetcher.Prefetched? {
        guard playback.forceFree != videoId else { return nil }
        let file = isJamSelection(videoId) ? nil : files.stream(for: videoId)
        guard let stream = file ?? downloads.stream(for: videoId) else { return nil }
        return .init(stream: stream, resolvedAt: .now, epoch: prefetcher.epoch)
    }

    /// Each item has its own ID, so a song queued after itself is told apart. A URL googlevideo refuses partway is
    /// refreshed only for the same file, so the download carries on from the same byte, with the issuing client's
    /// headers, as googlevideo checks them. The engine can't import YTMCore, so every URL passes the allowlist here.
    func audioItem(for track: Track, stream: ResolvedStream) throws(YTMError) -> AudioItem {
        if stream.url.isFileURL, isJamSelection(track.id), !downloads.holds(stream.url) { throw YTMError.blocked }
        itemSerial += 1
        let id = "\(track.id)#\(itemSerial)"
        let (key, bytes) = (DownloadedSong.key(videoId: track.id, itag: stream.itag), stream.contentLength)
        return try Self.audioItem(
            id: id, videoId: track.id, upload: track.isUpload, stream: stream,
            chooser: chooser, quality: streamQuality, signedIn: signedIn, local: downloads.holds(stream.url) || files.holds(stream.url),
            record: { Self.record(of: stream) }, analyses: automix?.analyses(for: key, bytes: bytes),
            analysed: { [weak self] analyses in
                Task { @MainActor in self?.keepAnalyses(analyses, for: key, bytes: bytes) }
            },
            refreshed: { [weak self] client in
                Task { @MainActor in self?.keepRefreshedClient(client, for: id) }
            }
        )
    }

    /// Only the playing and queued items' are kept, so items long gone don't pile up
    private func keepRefreshedClient(_ client: String?, for item: String) {
        var updated = refreshedClients.filter { $0.key == playback.itemID || $0.key == gapless.queued?.itemID }
        updated[item] = client
        if updated != refreshedClients { refreshedClients = updated }
    }

    /// `local` for a downloaded song's own file or the user's, the URLs the allowlist doesn't cover.
    nonisolated static func audioItem(
        id: String, videoId: String, upload: Bool, stream: ResolvedStream, chooser: StreamChooser, quality: AudioQuality,
        signedIn: Bool, local: Bool, record: (@Sendable () -> Data?)? = nil, analyses: AutomixAnalyses? = nil,
        analysed: (@Sendable (AutomixAnalyses) -> Void)? = nil, refreshed: (@Sendable (String?) -> Void)? = nil
    ) throws(YTMError) -> AudioItem {
        let head = stream.isLossless ? stream.losslessHead.flatMap { $0.count == Monochrome.headLength ? $0 : nil } : nil
        let pinned = head.map {
            AudioItem.Pinned(
                admits: HostAllowlist.allowsLossless, head: $0, total: stream.contentLength,
                reachable: { [url = stream.url] in await HostAllowlist.resolvesPublicly(url) },
                admitsAddress: HostAllowlist.admitsAddress
            )
        }
        guard local || (stream.isLossless ? HostAllowlist.allowsLossless(stream.url) && pinned != nil : HostAllowlist.allows(stream.url)) else {
            throw YTMError.blocked
        }
        // YouTube's loudness against its reference level, turned down or up while normalising.
        let loudness = -Float(stream.levelledLoudnessDb ?? 0)
        // The client of the URL last given, cut off should its fresh one be refused too.
        let client = OSAllocatedUnfairLock(initialState: stream.client)
        var item = AudioItem(
            id: id, url: stream.url, headers: stream.headers, contentLength: stream.contentLength,
            cacheKey: DownloadedSong.key(videoId: videoId, itag: stream.itag), loudnessDB: loudness,
            refresh: { again in
                // Never for a lossless copy, whose URL names no file to hold a fresh one to; recovery moves it to YouTube
                if stream.isLossless { throw YTMError.unreadable }
                let fresh = try await chooser.refresh(
                    videoId: videoId, wasPremium: stream.isPremium, itag: stream.itag,
                    cutOff: again ? client.withLock { $0 } : nil, signedIn: signedIn, quality: quality, upload: upload
                )
                client.withLock { $0 = fresh.client }
                guard fresh.itag == stream.itag, fresh.contentLength == stream.contentLength else { throw Self.otherFile }
                guard HostAllowlist.allows(fresh.url) else { throw YTMError.blocked }
                // A SABR address names no encode, so the URL's is checked against SABR's here
                if let sabr = fresh.sabr {
                    let lmt = URLComponents(url: stream.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "lmt" }?.value
                    guard lmt == String(sabr.lastModified) else { throw Self.otherFile }
                }
                refreshed?(fresh.client ?? fresh.webClient)
                return (url: fresh.url, headers: fresh.headers, fetch: chooser.sabrFetch(for: fresh))
            },
            record: record,
            fetch: local ? nil : chooser.sabrFetch(for: stream),
            analyses: analyses,
            analysed: analysed,
            cheapOnly: stream.isLossless,
            pinned: pinned
        )
        item.lastModified = stream.sabr?.lastModified
        if !local, !upload, stream.sabr == nil, !stream.isLossless {
            item.transfers = chooser.transfers(signedIn: signedIn, quality: quality)
        }
        return item
    }

    private nonisolated static let otherFile = YTMError(.unplayable, String(localized: "YouTube offered a different file partway through the song."))

    /// Also drops what was on its way for the old queue.
    func replaceQueue(with tracks: [Track], start: Int? = nil, shuffle: Bool) {
        // Before its place to start is dropped
        keepEpisodePosition()
        cancelStorySoundtrack()
        resetQueueWork()
        pendingPlay?.cancel()
        continuing?.cancel()
        let picked = start ?? (shuffle ? queue.randomBelow(tracks.count) : 0)
        queue.set(items: tracks, start: picked, shuffle: shuffle)
        forgetCurrentRefusal()
    }

    /// What a new queue drops, shared with Replay's soundtrack taking over and handing back
    func resetQueueWork() {
        playback.failures = 0
        // Chosen afresh, a song restored or dropped starts over
        playback.reopen = nil
        playback.resume = nil
        playback.extending = false
        smart.reset()
        autoplayed = nil
        autoplayTriedGeneration = nil
        exhaustedAutoplaySeed = nil
        extending?.cancel()
        autoplay?.cancel()
        smartShuffleTask?.cancel()
        smartShuffleTask = nil
        cancelAfterStart()
        cancelPrefetchNext()
        cancelPrefetchLyrics()
    }

    /// A chosen song gets a real try despite a refusal within the hour, or a dislike found as it plays
    func forgetCurrentRefusal() {
        if jamLink?.applyingGuestControl == true { pickedId = nil; return }
        guard let id = queue.current?.id else { return }
        chooser.forgetRefusal(of: id)
        pickedId = id
    }
}

/// Counted, so seeking to the same place again still counts as a change.
public struct Seek: Equatable, Sendable {
    public let count: Int
    /// In seconds.
    public let to: Double
    /// Left out of `==`
    public let at = ContinuousClock.now

    public static func == (lhs: Seek, rhs: Seek) -> Bool {
        lhs.count == rhs.count && lhs.to == rhs.to
    }
}
