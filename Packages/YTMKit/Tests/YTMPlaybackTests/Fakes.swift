import AVFoundation
import Synchronization
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

func song(_ id: String, album: String? = nil, number: Int? = nil, seconds: Int = 200, video: Bool = false) -> Track {
    Track(
        id: id, title: "Song \(id)", artists: [ArtistRef(id: "UC\(id)", name: "Artist")],
        album: album.map { AlbumRef(id: $0, name: "Album \($0)") }, duration: seconds, trackNumber: number, isVideo: video
    )
}

func songs(_ ids: String...) -> [Track] {
    ids.map { song($0) }
}

func downloaded(_ track: Track) -> DownloadedSong {
    DownloadedSong(track: track, stream: FakeMusic.stream(track.id), added: .now)
}

/// A page showing `tracks`, with the batch at `token` still to come
func partlyLoaded(
    _ tracks: [Track], header: PageHeader = PageHeader(title: "List", playlistId: "PL"), token: String = "PL#1"
) -> Page {
    Page(header: header, sections: [.tracks(TrackSection(title: "", tracks: tracks, mode: .section))], more: .tracks(token: token))
}

final class FakeMusic: MusicService {
    struct State {
        var signedIn = false
        var account = "a"
        var radios: [String: [Track]] = [:]
        var jamTracks: [String: Track] = [:]
        /// A song's radio for its first ask alone, as YouTube's changes between asks
        var firstRadios: [String: [Track]] = [:]
        /// The radio of any song without one of its own.
        var anyRadio: [Track] = []
        /// Songs whose streams fail, and radios and markers keyed as when held
        var failing: Set<String> = []
        /// Songs YouTube refuses for good, as if taken down
        var refused: Set<String> = []
        /// Songs the web client refuses for good too
        var webRefused: Set<String> = []
        /// Every stream fails as if offline
        var unreachable = false
        /// Songs only an AAC client plays, as when visionOS and the token path fail
        var lesser: Set<String> = []
        /// Premium answers by video ID; songs missing have no Premium formats.
        var premium: [String: Bool] = [:]
        var premiumFails = false
        /// The Premium path's player script can't be had.
        var playerUnprepared = false
        var lyrics: [String: Lyrics] = [:]
        var lyricsFail = false
        var lyricsOnHold = false
        /// Each site's lyrics by video ID, for choosing by hand
        var lyricsSources: [String: [LyricsSource: Lyrics]] = [:]
        /// Search results picked by hand, by record ID
        var records: [String: Lyrics] = [:]
        /// Captured parameters for wire-byte tests
        var lyricsCalls: [(id: String, duration: Int?)] = []
        var lyricsSourcesCalls: [(id: String, existing: Lyrics?, duration: Int?)] = []
        var markersCalls: [(videoId: String, includeChapters: Bool)] = []
        /// Each Premium ask's `wantTracking`
        var trackingFlags: [Bool] = []
        var segmentCalls: [(videoId: String, categories: Set<SegmentCategory>)] = []
        var loudness: [String: Double] = [:]
        var sung: [String: [Range<Double>]] = [:]
        var markers: [String: Markers] = [:]
        /// Songs YouTube labels AI
        var aiTagged: Set<String> = []
        var segments: [String: [SkipSegment]] = [:]
        var songVersions: [String: Track] = [:]
        /// Playlists and albums as `page` and `loadStep` serve them, a batch at a time.
        var playlistBatches: [String: [[Track]]] = [:]
        /// Batch tokens, as `PL#1`, that fail as YouTube's do: the page ends there, not whole.
        var failingBatches: Set<String> = []
        /// Playlists whose whole read goes round before every song came
        var cutShort: Set<String> = []
        var ratings: [String: Rating] = [:]
        var createdPlaylistIDs: [[String]] = []
        /// Songs saved before a new playlist fails
        var playlistTakes: Int?
        /// Where a play reported goes on to send its watch time.
        var watchTime: WatchTime?
        /// Streams, pages and cards' tracks held back until `release`, as a slow network.
        var held: Set<String> = []
        var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
        var calls: [String] = []
        /// Free stream sizes, 1000 bytes otherwise
        var lengths: [String: Int64] = [:]
    }

    let state = Mutex(State())

    func set(_ change: @Sendable (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    var calls: [String] { state.withLock(\.calls) }
    var trackingFlags: [Bool] { state.withLock(\.trackingFlags) }
    var lyricsAsked: [String] { calls.filter { $0.hasPrefix("lyrics") || $0.hasPrefix("sources") } }

    /// Lets what is held for `videoId`, or a card's ID, through for good.
    func release(_ videoId: String) {
        let waiting = state.withLock { state in
            state.held.remove(videoId)
            return state.waiting.removeValue(forKey: videoId) ?? []
        }
        for continuation in waiting { continuation.resume() }
    }

    private func log(_ call: String) {
        state.withLock { $0.calls.append(call) }
    }

    var isSignedIn: Bool {
        get async { state.withLock(\.signedIn) }
    }

    var accountID: String? {
        get async { state.withLock { $0.signedIn ? $0.account : nil } }
    }

    static func stream(_ videoId: String, premium: Bool = false) -> ResolvedStream {
        var stream = ResolvedStream(
            url: URL(string: "https://rr1.googlevideo.com/videoplayback?id=\(videoId)") ?? URL(filePath: "/"),
            headers: [:], itag: premium ? 774 : 251, codec: .opus, contentLength: 1000, bitrate: 160_000,
            duration: 200, loudnessDb: 3, isPremium: premium
        )
        stream.client = premium ? nil : "VISIONOS"
        return stream
    }

    private func waitWhileHeld(_ id: String) async {
        guard state.withLock({ $0.held.contains(id) }) else { return }
        await withCheckedContinuation { continuation in
            let wait = state.withLock { state in
                guard state.held.contains(id) else { return false }
                state.waiting[id, default: []].append(continuation)
                return true
            }
            if !wait { continuation.resume() }
        }
    }

    func stream(videoId: String, quality: AudioQuality, itag: Int?) async throws -> ResolvedStream {
        log(itag.map { "stream \(videoId) \($0)" } ?? "stream \(videoId)")
        await waitWhileHeld(videoId)
        if state.withLock(\.unreachable) { throw YTMError(.network, "You're offline.") }
        if state.withLock({ $0.failing.contains(videoId) }) { throw YTMError(.unplayable, "No audio.") }
        if state.withLock({ $0.refused.contains(videoId) }) { throw YTMError(.unavailable, "Video unavailable") }
        var stream = Self.stream(videoId)
        if let length = state.withLock({ $0.lengths[videoId] }) {
            stream.contentLength = length
            // The same file at a fresh address each time, as YouTube's are
            stream.url.append(queryItems: ["itag": "251", "clen": "\(length)", "lmt": "1", "n": UUID().uuidString].map { URLQueryItem(name: $0, value: $1) })
        }
        if state.withLock({ $0.lesser.contains(videoId) }) { stream.client = ClientProfile.iOSProducer.name }
        return stream
    }

    func cutOffStreams(of client: String) async {
        log("cut off \(client)")
    }

    func sabrFetch(for stream: ResolvedStream) -> AudioItem.Fetch? { nil }

    func lyricsHeld(since start: ContinuousClock.Instant) -> Bool { state.withLock(\.lyricsOnHold) }

    func premiumStream(
        videoId: String, anyFormat: Bool, maxKbps: Int?, wantTracking: Bool, awaitFresh: Bool
    ) async throws -> PremiumOutcome {
        log("premium \(videoId)")
        state.withLock { $0.trackingFlags.append(wantTracking) }
        await waitWhileHeld("premium \(videoId)")
        let (fails, unprepared, has) = state.withLock { ($0.premiumFails, $0.playerUnprepared, $0.premium[videoId]) }
        if unprepared { throw YTMError.playerUnprepared }
        if fails { throw YTMError(.http, "Premium failed.") }
        if state.withLock(\.unreachable) { throw YTMError(.network, "You're offline.") }
        if state.withLock({ $0.webRefused.contains(videoId) }) { throw YTMError(.unavailable, "Video unavailable") }
        switch has {
        case true?: return .stream(Self.stream(videoId, premium: true))
        case false?, nil: return anyFormat ? .stream(Self.stream(videoId)) : .noPremiumFormats
        }
    }

    func preparePremium() async {
        log("prepare")
    }

    func suspectPremiumPlayer() async {
        log("suspect")
    }

    func jamTracks(videoIds: [String]) async throws -> [Track] {
        let call = "jam " + videoIds.joined(separator: " ")
        log(call)
        await waitWhileHeld(call)
        if state.withLock({ $0.failing.contains(call) }) { throw YTMError(.unavailable, "No song.") }
        return state.withLock { state in videoIds.map { state.jamTracks[$0] ?? song($0) } }
    }

    func radio(videoId: String) async throws -> [Track] {
        log("radio \(videoId)")
        await waitWhileHeld("radio \(videoId)")
        if state.withLock({ $0.failing.contains("radio \(videoId)") }) { throw YTMError(.network, "No connection.") }
        return state.withLock { $0.firstRadios.removeValue(forKey: videoId) ?? $0.radios[videoId] ?? $0.anyRadio }
    }

    func radio(playlistId: String) async throws -> [Track] {
        log("radio \(playlistId)")
        return state.withLock { $0.radios[playlistId] } ?? []
    }

    func tracks(of card: Card) async throws -> [Track] {
        log("tracks \(card.id)")
        await waitWhileHeld(card.id)
        return state.withLock { $0.radios[card.id] } ?? []
    }

    func playlistTracks(_ playlistId: String) async throws -> [Track] {
        log("playlist \(playlistId)")
        await waitWhileHeld("playlist \(playlistId)")
        return state.withLock { $0.radios[playlistId] } ?? []
    }

    func playlistStamp(_ playlistId: String) async throws -> PlaylistStamp {
        log("stamp \(playlistId)")
        let ids = state.withLock { $0.radios[playlistId] ?? [] }.map(\.id)
        return PlaylistStamp(ids: ids, count: ids.count)
    }

    func wholePlaylistTracks(_ playlistId: String) async throws -> [Track] {
        let tracks = try await playlistTracks(playlistId)
        guard !state.withLock({ $0.cutShort.contains(playlistId) }) else { throw PlaylistCutShort(tracks: tracks) }
        return tracks
    }

    func page(_ route: Route, sorts: [LibraryList: LibrarySort]) async throws -> Page {
        let id: String
        switch route {
        case .playlist(let playlist), .album(let playlist), .artist(let playlist): id = playlist
        default: throw YTMError(.notFound, "No such page.")
        }
        log("page \(id)")
        await waitWhileHeld(id)
        let batches = state.withLock { $0.playlistBatches[id] } ?? []
        return Page(
            // An uploaded artist's page has no playlist
            header: PageHeader(title: id, playlistId: route.isUpload ? nil : id),
            sections: [.tracks(TrackSection(title: "", tracks: batches.first ?? [], mode: .section))],
            more: batches.count > 1 ? .tracks(token: "\(id)#1") : nil
        )
    }

    func loadStep(_ page: Page) async throws -> (page: Page, whole: Bool) {
        guard case .tracks(let token, _, _, _)? = page.more, let id = token.split(separator: "#").first.map(String.init),
              let step = token.split(separator: "#").last.flatMap({ Int($0) }),
              case .tracks(var section)? = page.sections.first else { return (page, true) }
        log("more \(token)")
        await waitWhileHeld("more \(token)")
        var page = page
        if state.withLock({ $0.failingBatches.contains(token) }) {
            page.more = nil
            return (page, false)
        }
        let batches = state.withLock { $0.playlistBatches[id] } ?? []
        section.tracks += batches.indices.contains(step) ? batches[step] : []
        page.sections[0] = .tracks(section)
        page.more = step + 1 < batches.count ? .tracks(token: "\(id)#\(step + 1)") : nil
        return (page, true)
    }

    func songVersion(of video: Track) async throws -> Track? {
        log("version \(video.id)")
        await waitWhileHeld("version \(video.id)")
        if state.withLock({ $0.unreachable || $0.failing.contains("version \(video.id)") }) {
            throw YTMError(.network, "No connection.")
        }
        return state.withLock { $0.songVersions[video.id] }
    }

    func lyrics(for song: Track, excluding wrong: Set<LyricsSource>) async throws -> Lyrics? {
        log("lyrics \(song.id)" + (wrong.isEmpty ? "" : " without \(wrong.map(\.rawValue).sorted().joined(separator: ","))"))
        state.withLock { $0.lyricsCalls.append((song.id, song.duration)) }
        await waitWhileHeld("lyrics \(song.id)")
        if state.withLock(\.lyricsFail) { throw YTMError(.network, "No connection.") }
        return state.withLock { $0.lyrics[song.id] }
    }

    func lyrics(for song: Track, from sources: Set<LyricsSource>) async -> [LyricsSource: Lyrics] {
        log("sources \(song.id) \(sources.map(\.rawValue).sorted().joined(separator: ","))")
        return state.withLock { $0.lyricsSources[song.id] ?? [:] }.filter { sources.contains($0.key) }
    }

    func lyrics(record: String, from source: LyricsSource) async -> Lyrics? {
        log("record \(source.rawValue) \(record)")
        return state.withLock { $0.records[record] }
    }

    func lyricsSources(for song: Track, existing: Lyrics?) async -> [LyricsSource: Lyrics] {
        state.withLock { $0.lyricsSourcesCalls.append((song.id, existing, song.duration)) }
        return await lyrics(for: song, from: Set(LyricsSource.allCases))
    }

    func sung(videoId: String) async throws -> [Range<Double>]? {
        log("sung \(videoId)")
        await waitWhileHeld("sung \(videoId)")
        if Task.isCancelled { log("cancelled sung \(videoId)") }
        return state.withLock { $0.sung[videoId] }
    }

    func markers(videoId: String, includeChapters: Bool) async throws -> Markers {
        log("markers \(videoId)")
        state.withLock { $0.markersCalls.append((videoId, includeChapters)) }
        await waitWhileHeld("markers \(videoId)")
        if state.withLock({ $0.failing.contains("markers \(videoId)") }) { throw YTMError(.network, "No connection.") }
        return state.withLock { $0.markers[videoId] } ?? Markers(replays: nil, chapters: [])
    }

    func isAITagged(videoId: String) async throws -> Bool {
        log("aiTag \(videoId)")
        await waitWhileHeld("aiTag \(videoId)")
        if state.withLock({ $0.failing.contains("aiTag \(videoId)") }) { throw YTMError(.network, "No connection.") }
        return state.withLock { $0.aiTagged.contains(videoId) }
    }

    func loudness(videoId: String) async throws -> Double? {
        log("loudness \(videoId)")
        await waitWhileHeld(videoId)
        if state.withLock(\.unreachable) { throw YTMError(.network, "You're offline.") }
        if state.withLock({ $0.failing.contains(videoId) }) { throw YTMError(.unplayable, "No audio.") }
        return state.withLock { $0.loudness[videoId] } ?? Self.stream(videoId).loudnessDb
    }

    func skipSegments(videoId: String, categories: Set<SegmentCategory>) async throws -> [SkipSegment] {
        log("segments \(videoId)")
        state.withLock { $0.segmentCalls.append((videoId, categories)) }
        return state.withLock { $0.segments[videoId] ?? [] }.filter { categories.contains($0.category) }
    }

    func rating(videoId: String) async throws -> Rating {
        log("rating \(videoId)")
        return state.withLock { $0.ratings[videoId] } ?? .none
    }

    func rate(videoId: String, _ rating: Rating, as channel: String?) async throws {
        if let channel, state.withLock({ $0.account != channel }) { throw CancellationError() }
        if state.withLock(\.unreachable) { throw YTMError(.network, "You're offline.") }
        log("rate \(videoId) \(rating.rawValue)")
    }

    func createPlaylist(title: String, videoIds: [String]) async throws -> String {
        log("create \(videoIds.count)")
        state.withLock { $0.createdPlaylistIDs.append(videoIds) }
        if let takes = state.withLock(\.playlistTakes) {
            throw PartlySaved(playlistId: "PL1", saved: takes, reason: YTMError(.refused, "YouTube didn't change the playlist."))
        }
        return "PL1"
    }

    func reportPlay(videoId: String) async throws -> WatchTime? {
        log("report \(videoId)")
        return state.withLock(\.watchTime)
    }

    func reportWatchTime(_ ping: WatchTime, _ watched: Watched) async throws {
        log("watchtime \(ping.url(for: watched).query(percentEncoded: true) ?? "")")
    }
}

@MainActor final class FakeAudio: AudioOutput {
    let events = AsyncStream<AudioEvent> { _ in }
    var onProgress: (@MainActor @Sendable (String) -> Void)?
    var currentTime = 0.0
    var bufferedFraction = 0.0
    var equaliser: (enabled: Bool, gains: [Float]) = (false, [])
    var normalise: Float? = 1
    var crossfeed: Float = 0
    var widen = false
    var mono = false
    var balance: Float = 0
    var pauseOnUnplug = true
    var skipSilence = false
    var automixModels: AudioPlayer.ModelFiles = (nil, nil, nil)
    var cacheLimitBytes = Int64.max
    var isMuted = false
    var fade: Float = 1
    private(set) var speed = 1.0
    private(set) var keepsPitch = true

    func setSpeed(_ speed: Double, keepingPitch: Bool) {
        (self.speed, keepsPitch) = (speed, keepingPitch)
    }

    var reverb: AVAudioUnitReverbPreset?
    var reverbMix: Float = 0.5
    private(set) var played: [(item: AudioItem, from: Double, paused: Bool)] = []
    private(set) var next: AudioItem?
    private(set) var warmed: [AudioItem] = []
    private(set) var guessed: [AudioItem] = []
    private(set) var nextTransition = Transition.gapless
    private(set) var nextSung = Sung()
    private(set) var seeks: [Double] = []
    private(set) var loops: [ClosedRange<Double>?] = []
    private(set) var log: [String] = []
    /// Items that blended out of the one before, and those of them that echoed it out
    private(set) var blended: [String] = []
    private(set) var echoed: [String] = []
    /// Records of whole files in the play cache, by cache key
    private nonisolated let cachedState = Mutex<[String: Data]>([:])
    var cached: [String: Data] {
        get { cachedState.withLock { $0 } }
        set { cachedState.withLock { $0 = newValue } }
    }
    private(set) var removedCopies: [String] = []
    private(set) var prepares = 0

    nonisolated func cachedRecords(prefix: String) async -> [Data] {
        cachedState.withLock { $0.filter { $0.key.hasPrefix(prefix) }.map(\.value) }
    }

    func removeCachedCopy(_ key: String) {
        removedCopies.append(key)
        cached[key] = nil
    }

    func removeLosslessCopies() {}

    func playingFormat(of _: String) async -> PlayingFormat? { nil }

    func play(_ item: AudioItem, from seconds: Double, paused: Bool, blending: Bool, echoing: Bool) {
        played.append((item, seconds, paused))
        if blending { blended.append(item.id) }
        if echoing { echoed.append(item.id) }
        currentTime = seconds
        next = nil
        log.append("play \(item.id)")
    }

    func setNext(_ item: AudioItem?, _ transition: Transition, sung: Sung) {
        next = item
        nextTransition = transition
        nextSung = sung
        log.append("next \(item?.id ?? "nil")")
    }

    func updateNextSung(_ sung: Sung) {
        nextSung = sung
    }

    func warm(_ item: AudioItem, guess: Bool) {
        if guess { guessed.append(item) } else { warmed.append(item) }
    }

    func pause() { log.append("pause") }
    func resume() { log.append("resume") }

    private(set) var outputHold: AudioPlayer.OutputHold?

    func stop(output: AudioPlayer.OutputHold) {
        outputHold = output
        next = nil
        bufferedFraction = 0
        log.append("stop")
    }

    func seek(to seconds: Double, blending: Bool) {
        seeks.append(seconds)
        currentTime = seconds
    }

    func setLoop(_ span: ClosedRange<Double>?) {
        loops.append(span)
    }

    func prepare() {
        prepares += 1
    }

    func rebuild() {
        next = nil
        log.append("rebuild")
    }
}

actor FakeScrobbler: Scrobbling, Loving {
    nonisolated let name = "Fake"
    nonisolated let isConnected = true
    nonisolated let accessRevoked = AsyncStream<Void> { _ in }
    private(set) var online = true
    private(set) var nowPlaying: [String] = []
    private(set) var scrobbled: [String] = []
    private(set) var loved: [String] = []
    /// Set if a love started before the last one ended
    private(set) var overlapped = false
    private var loving = false

    func setOnline(_ online: Bool) {
        self.online = online
    }

    func nowPlaying(_ track: Track) async {
        nowPlaying.append(track.id)
    }

    func scrobble(_ track: Track, startedAt: Date) async {
        scrobbled.append(track.id)
    }

    func love(_ track: Track, _ loved: Bool) async {
        if loving { overlapped = true }
        loving = true
        self.loved.append("\(loved ? "love" : "unlove") \(track.id)")
        // Stands in for the request, letting another call in if one was sent alongside
        await Task.yield()
        loving = false
    }
}

@MainActor final class FakeListeningSession: ListeningSession {
    var available = true
    private(set) var log: [String] = []
    private var lost: (@MainActor () -> Void)?

    func beginListening(lost: @escaping @MainActor () -> Void) async -> Bool {
        log.append("begin")
        self.lost = lost
        return available
    }

    func endListening() {
        log.append("end")
        lost = nil
    }

    /// As a play or a call takes the session back
    func lose() {
        let lost = lost
        self.lost = nil
        lost?()
    }
}
