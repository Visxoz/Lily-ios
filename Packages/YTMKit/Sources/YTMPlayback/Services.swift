import AVFoundation
import YTMAudio
import YTMCore

// The seams the player talks through, so its logic can be tested without YouTube or a sound device.

protocol MusicService: Sendable {
    var isSignedIn: Bool { get async }
    /// The login and channel in use, nil signed out
    var accountID: String? { get async }
    func stream(videoId: String, quality: AudioQuality, itag: Int?) async throws -> ResolvedStream
    func cutOffStreams(of client: String) async
    func sabrFetch(for stream: ResolvedStream) -> AudioItem.Fetch?
    func premiumStream(
        videoId: String, anyFormat: Bool, maxKbps: Int?, wantTracking: Bool, awaitFresh: Bool
    ) async throws -> PremiumOutcome
    func preparePremium() async
    func suspectPremiumPlayer() async
    func radio(videoId: String) async throws -> [Track]
    func jamTracks(videoIds: [String]) async throws -> [Track]
    func radio(playlistId: String) async throws -> [Track]
    func tracks(of card: Card) async throws -> [Track]
    func playlistTracks(_ playlistId: String) async throws -> [Track]
    func wholePlaylistTracks(_ playlistId: String) async throws -> [Track]
    func playlistStamp(_ playlistId: String) async throws -> PlaylistStamp
    func page(_ route: Route, sorts: [LibraryList: LibrarySort]) async throws -> Page
    func loadStep(_ page: Page) async throws -> (page: Page, whole: Bool)
    func songVersion(of video: Track) async throws -> Track?
    func lyrics(for song: Track, excluding wrong: Set<LyricsSource>) async throws -> Lyrics?
    func lyrics(for song: Track, from sources: Set<LyricsSource>) async -> [LyricsSource: Lyrics]
    func lyrics(record: String, from source: LyricsSource) async -> Lyrics?
    func lyricsSources(for song: Track, existing: Lyrics?) async -> [LyricsSource: Lyrics]
    func lyricsHeld(since start: ContinuousClock.Instant) -> Bool
    func sung(videoId: String) async throws -> [Range<Double>]?
    func markers(videoId: String, includeChapters: Bool) async throws -> Markers
    func isAITagged(videoId: String) async throws -> Bool
    func loudness(videoId: String) async throws -> Double?
    func skipSegments(videoId: String, categories: Set<SegmentCategory>) async throws -> [SkipSegment]
    func rating(videoId: String) async throws -> Rating
    func rate(videoId: String, _ rating: Rating) async throws
    func createPlaylist(title: String, videoIds: [String]) async throws -> String
    func reportPlay(videoId: String) async throws -> WatchTime?
    func reportWatchTime(_ ping: WatchTime, _ watched: Watched) async throws
}

extension YTMusic: MusicService {
    var isSignedIn: Bool {
        get async { await auth.isSignedIn }
    }

    var accountID: String? {
        get async {
            let identity = await auth.identity
            return identity.id.map { "\($0.uuidString) \(identity.page ?? "")" }
        }
    }
}

@MainActor protocol AudioOutput: AnyObject, Sendable {
    var events: AsyncStream<AudioEvent> { get }
    var onProgress: (@MainActor @Sendable (String) -> Void)? { get set }
    var currentTime: Double { get }
    var bufferedFraction: Double { get }
    var equaliser: (enabled: Bool, gains: [Float]) { get set }
    var normalise: Float? { get set }
    var crossfeed: Float { get set }
    var widen: Bool { get set }
    var mono: Bool { get set }
    var balance: Float { get set }
    var pauseOnUnplug: Bool { get set }
    var skipSilence: Bool { get set }
    var automixModels: AudioPlayer.ModelFiles { get set }
    var cacheLimitBytes: Int64 { get set }
    var isMuted: Bool { get set }
    var fade: Float { get set }
    var speed: Double { get }
    var keepsPitch: Bool { get }
    func setSpeed(_ speed: Double, keepingPitch: Bool)
    var reverb: AVAudioUnitReverbPreset? { get set }
    var reverbMix: Float { get set }
    func play(_ item: AudioItem, from seconds: Double, paused: Bool, blending: Bool, echoing: Bool)
    func setNext(_ item: AudioItem?, _ transition: Transition, sung: Sung)
    func updateNextSung(_ sung: Sung)
    func warm(_ item: AudioItem, guess: Bool)
    func pause()
    func resume()
    func stop(output: AudioPlayer.OutputHold)
    func seek(to seconds: Double, blending: Bool)
    func setLoop(_ span: ClosedRange<Double>?)
    func prepare()
    func rebuild()
    nonisolated func cachedRecords(prefix: String) async -> [Data]
    func removeCachedCopy(_ key: String)
    func removeLosslessCopies()
    func playingFormat(of id: String) async -> PlayingFormat?
}

extension AudioPlayer: AudioOutput {}

@MainActor protocol ListeningSession: AnyObject {
    /// Hands the audio session to the microphone, false if it can't be had, as during a call. `lost` is called should a
    /// play or a call take it back
    func beginListening(lost: @escaping @MainActor () -> Void) async -> Bool
    /// Back to playback, unless it was taken back already
    func endListening()
}

extension AudioSessionController: ListeningSession {}

protocol Scrobbling: Sendable {
    var name: String { get }
    /// Lock-free session check so disconnected users skip wakeup timers and actor hops
    var isConnected: Bool { get }
    /// Yields when the account stops allowing access.
    var accessRevoked: AsyncStream<Void> { get }
    func setOnline(_ online: Bool) async
    func nowPlaying(_ track: Track) async
    func scrobble(_ track: Track, startedAt: Date) async
}

/// Last.fm, the only service with loves
protocol Loving: Sendable {
    func love(_ track: Track, _ loved: Bool) async
}

extension ScrobbleService: Scrobbling, Loving {}
