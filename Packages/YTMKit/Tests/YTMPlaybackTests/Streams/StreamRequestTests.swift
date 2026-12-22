import Synchronization
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

struct StreamRequestTests {
    @Test func onlyTheSameAccountAndQualityShareLiveAudio() {
        let chooser = StreamChooser(music: FakeMusic())
        let high = chooser.transfers(signedIn: true, quality: .high)
        #expect(chooser.transfers(signedIn: true, quality: .high) === high)
        #expect(chooser.transfers(signedIn: false, quality: .high) !== high)
        #expect(chooser.transfers(signedIn: true, quality: .normal) !== high)
        chooser.reset()
        #expect(chooser.transfers(signedIn: true, quality: .high) !== high)
    }

    @Test(arguments: [false, true])
    func playbackJoinsADownloadButStillCountsPremium(premium: Bool) async throws {
        let music = FakeMusic()
        let hold = premium ? "premium a" : "a"
        music.set {
            $0.held = [hold]
            $0.premium["a"] = premium
        }
        defer { music.release(hold) }
        let chooser = StreamChooser(music: music)
        func request(counting: Bool) -> Task<ResolvedStream, any Error> {
            Task {
                try await chooser.resolve(videoId: "a", wantPremium: premium, signedIn: premium, quality: .high, counting: counting)
            }
        }
        let download = request(counting: false)
        try await waitFor { !music.calls.isEmpty }
        let playback = request(counting: true)
        try await waitFor {
            if premium { return await chooser.premiumRequests.waiterCount == 2 }
            return await chooser.plainRequests.waiterCount == 2
        }
        music.release(hold)
        let copy = try await download.value
        let stream = try await playback.value
        #expect(stream == copy && stream.isPremium == premium)
        #expect(chooser.status == (premium ? .premium : .unknown))
        #expect(music.calls == [premium ? "premium a" : "stream a"])
        _ = try await request(counting: true).value
        #expect(music.calls.count == 2, "a later request gets a fresh URL")
    }

    @Test func cancelledPlaybackLeavesTheDownloadRunningWithoutCountingIt() async throws {
        let music = FakeMusic()
        music.set {
            $0.held = ["premium a"]
            $0.premium["a"] = true
        }
        defer { music.release("premium a") }
        let chooser = StreamChooser(music: music)
        let playback = Task { try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high) }
        let download = Task { try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high, counting: false) }
        try await waitFor { await chooser.premiumRequests.waiterCount == 2 }
        playback.cancel()
        try await waitFor { await chooser.premiumRequests.waiterCount == 1 }
        music.release("premium a")
        await #expect(throws: CancellationError.self) { try await playback.value }
        let copy = try await download.value
        #expect(copy.isPremium && chooser.status == .unknown)
        #expect(music.calls == ["premium a"])
    }

    @Test func theAccountQualityAndRecoveryPathEachRequireAFreshAddress() async throws {
        let music = FakeMusic()
        music.set { $0.held = ["a"] }
        defer { music.release("a") }
        let chooser = StreamChooser(music: music)
        func request(_ quality: AudioQuality, signedIn: Bool = true, reopening: Bool = false) -> Task<ResolvedStream, any Error> {
            Task { try await chooser.resolve(videoId: "a", wantPremium: false, signedIn: signedIn, quality: quality, reopening: reopening) }
        }
        let first = request(.high)
        try await waitFor { music.calls.count == 1 }
        chooser.reset()
        let requests = [first, request(.high), request(.low), request(.high, signedIn: false), request(.high, reopening: true)]
        try await waitFor { music.calls.count == requests.count }
        music.release("a")
        for request in requests { _ = try await request.value }
    }

    @Test func missesFromAnOldAccountNeverMakeANewOneSkipPremium() async throws {
        let music = FakeMusic()
        let ids = (0..<PremiumCounters.notPremiumAfter).map { "old\($0)" }
        music.set { $0.held = Set(ids.map { "premium \($0)" }) }
        defer { for id in ids { music.release("premium \(id)") } }
        let chooser = StreamChooser(music: music)
        func download(_ id: String) -> Task<ResolvedStream, any Error> {
            Task {
                try await chooser.resolve(videoId: id, wantPremium: true, signedIn: true, quality: .high, counting: false, softSkip: true)
            }
        }
        let stale = ids.map(download)
        try await waitFor { music.calls.count == ids.count }
        chooser.reset()
        let fresh = download(ids[0])
        try await waitFor { music.calls.count == ids.count + 1 }
        for id in ids { music.release("premium \(id)") }
        for task in stale + [fresh] { _ = try await task.value }
        _ = try await download("new").value
        #expect(music.calls.contains("premium new"))
    }

    @Test func concurrentUploadResolvesCoalesceAndRefreshBypassesCoalescing() async throws {
        let music = FakeMusic()
        music.set {
            $0.held = ["premium u"]
            $0.premium["u"] = true
        }
        defer { music.release("premium u") }
        let chooser = StreamChooser(music: music)
        let first = Task { try await chooser.resolve(videoId: "u", wantPremium: true, signedIn: true, quality: .high, upload: true) }
        try await waitFor { !music.calls.isEmpty }
        let second = Task { try await chooser.resolve(videoId: "u", wantPremium: true, signedIn: true, quality: .high, upload: true) }
        try await waitFor { await chooser.premiumRequests.waiterCount == 2 }
        let refreshed = Task {
            try await chooser.refresh(videoId: "u", wasPremium: false, itag: 251, cutOff: nil, signedIn: true, quality: .high, upload: true)
        }
        try await waitFor { music.calls.filter { $0 == "premium u" }.count == 2 }
        music.release("premium u")
        let (a, b, fresh) = try await (first.value, second.value, refreshed.value)
        #expect(a == b && fresh == a)
        #expect(music.calls.filter { $0 == "premium u" }.count == 2, "two resolves coalesce while refresh asks afresh")
    }

    @Test func playbackDoesNotJoinUntrackedDownloadWhileDownloadJoinsTrackedPlayback() async throws {
        let music = TrackingMusic()
        music.set {
            $0.held = ["premium a", "premium b"]
            $0.premium["a"] = true
            $0.premium["b"] = true
        }
        defer {
            music.release("premium a")
            music.release("premium b")
        }
        let chooser = StreamChooser(music: music)

        // Download starts first without tracking, playback must fire its own tracked resolve
        let downloadFirst = Task {
            try await chooser.resolve(
                videoId: "a", wantPremium: true, signedIn: true, quality: .high, counting: false, wantTracking: false
            )
        }
        try await waitFor { music.trackingFlags.count == 1 }
        let playbackAfter = Task {
            try await chooser.resolve(
                videoId: "a", wantPremium: true, signedIn: true, quality: .high, counting: true, wantTracking: true
            )
        }
        try await waitFor { music.trackingFlags.count == 2 }
        #expect(music.trackingFlags == [false, true], "playback never joins an untracked download resolve")
        music.release("premium a")
        _ = try await (downloadFirst.value, playbackAfter.value)

        // Playback starts first with tracking, download still coalesces onto it
        music.clearFlags()
        let playbackFirst = Task {
            try await chooser.resolve(
                videoId: "b", wantPremium: true, signedIn: true, quality: .high, counting: true, wantTracking: true
            )
        }
        try await waitFor { music.trackingFlags.count == 1 }
        let downloadAfter = Task {
            try await chooser.resolve(
                videoId: "b", wantPremium: true, signedIn: true, quality: .high, counting: false, wantTracking: false
            )
        }
        try await waitFor { await chooser.premiumRequests.waiterCount == 2 }
        #expect(music.trackingFlags == [true], "download coalesces onto the running tracked resolve")
        music.release("premium b")
        _ = try await (playbackFirst.value, downloadAfter.value)
    }
}

/// Forwards `wantTracking` via `PremiumStreamOptions` so coalescing tests can inspect tracking flags
private final class TrackingMusic: MusicService, PremiumStreamOptions {
    private let inner = FakeMusic()
    private let flags = Mutex<[Bool]>([])

    var trackingFlags: [Bool] { flags.withLock(\.self) }
    func clearFlags() { flags.withLock { $0.removeAll() } }
    func set(_ change: @Sendable (inout FakeMusic.State) -> Void) { inner.set(change) }
    func release(_ id: String) { inner.release(id) }

    var isSignedIn: Bool { get async { await inner.isSignedIn } }
    func stream(videoId: String, quality: AudioQuality, itag: Int?) async throws -> ResolvedStream {
        try await inner.stream(videoId: videoId, quality: quality, itag: itag)
    }
    func cutOffStreams(of client: String) async { await inner.cutOffStreams(of: client) }
    func sabrFetch(for stream: ResolvedStream) -> AudioItem.Fetch? { inner.sabrFetch(for: stream) }
    func lyricsHeld(since start: ContinuousClock.Instant) -> Bool { inner.lyricsHeld(since: start) }
    func premiumStream(videoId: String, anyFormat: Bool, maxKbps: Int?) async throws -> PremiumOutcome {
        try await premiumStream(videoId: videoId, anyFormat: anyFormat, maxKbps: maxKbps, wantTracking: true, awaitFresh: false)
    }
    func premiumStream(
        videoId: String, anyFormat: Bool, maxKbps: Int?, wantTracking: Bool, awaitFresh: Bool
    ) async throws -> PremiumOutcome {
        flags.withLock { $0.append(wantTracking) }
        return try await inner.premiumStream(videoId: videoId, anyFormat: anyFormat, maxKbps: maxKbps)
    }
    func preparePremium() async { await inner.preparePremium() }
    func suspectPremiumPlayer() async { await inner.suspectPremiumPlayer() }
    func jamTracks(videoIds: [String]) async throws -> [Track] { try await inner.jamTracks(videoIds: videoIds) }
    func radio(videoId: String) async throws -> [Track] { try await inner.radio(videoId: videoId) }
    func radio(playlistId: String) async throws -> [Track] { try await inner.radio(playlistId: playlistId) }
    func tracks(of card: Card) async throws -> [Track] { try await inner.tracks(of: card) }
    func playlistTracks(_ playlistId: String) async throws -> [Track] { try await inner.playlistTracks(playlistId) }
    func wholePlaylistTracks(_ playlistId: String) async throws -> [Track] { try await inner.wholePlaylistTracks(playlistId) }
    func playlistStamp(_ playlistId: String) async throws -> PlaylistStamp { try await inner.playlistStamp(playlistId) }
    func page(_ route: Route, sorts: [LibraryList: LibrarySort]) async throws -> Page { try await inner.page(route, sorts: sorts) }
    func loadStep(_ page: Page) async throws -> (page: Page, whole: Bool) { try await inner.loadStep(page) }
    func songVersion(of video: Track) async throws -> Track? { try await inner.songVersion(of: video) }
    func lyrics(for song: Track, excluding wrong: Set<LyricsSource>) async throws -> Lyrics? {
        try await inner.lyrics(for: song, excluding: wrong)
    }
    func lyrics(for song: Track, from sources: Set<LyricsSource>) async -> [LyricsSource: Lyrics] {
        await inner.lyrics(for: song, from: sources)
    }
    func lyrics(record: String, from source: LyricsSource) async -> Lyrics? {
        await inner.lyrics(record: record, from: source)
    }
    func lyricsSources(for song: Track, existing: Lyrics?) async -> [LyricsSource: Lyrics] {
        await inner.lyricsSources(for: song, existing: existing)
    }
    func sung(videoId: String) async throws -> [Range<Double>]? { try await inner.sung(videoId: videoId) }
    func markers(videoId: String, includeChapters: Bool) async throws -> Markers {
        try await inner.markers(videoId: videoId, includeChapters: includeChapters)
    }
    func isAITagged(videoId: String) async throws -> Bool { try await inner.isAITagged(videoId: videoId) }
    func loudness(videoId: String) async throws -> Double? { try await inner.loudness(videoId: videoId) }
    func skipSegments(videoId: String, categories: Set<SegmentCategory>) async throws -> [SkipSegment] {
        try await inner.skipSegments(videoId: videoId, categories: categories)
    }
    func rating(videoId: String) async throws -> Rating { try await inner.rating(videoId: videoId) }
    func rate(videoId: String, _ rating: Rating) async throws { try await inner.rate(videoId: videoId, rating) }
    func createPlaylist(title: String, videoIds: [String]) async throws -> String {
        try await inner.createPlaylist(title: title, videoIds: videoIds)
    }
    func reportPlay(videoId: String) async throws -> WatchTime? { try await inner.reportPlay(videoId: videoId) }
    func reportWatchTime(_ ping: WatchTime, _ watched: Watched) async throws { try await inner.reportWatchTime(ping, watched) }
}
