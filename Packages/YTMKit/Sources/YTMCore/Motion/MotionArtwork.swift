import CoreGraphics
import Foundation
import os

/// Moving art kept on disk as clips and stills, a song's Spotify Canvas once signed in and its album's Apple cover,
/// else its square Tidal one
public actor MotionArtwork {
    public static let shared = MotionArtwork(
        directory: URL.cachesDirectory.appending(path: "motion", directoryHint: .isDirectory),
        configDirectory: URL.applicationSupportDirectory.appending(path: "Lily/motion", directoryHint: .isDirectory),
        storefront: Locale.current.region?.identifier.lowercased() ?? "us"
    )

    /// Songs and albums whose answer is kept for the launch, at a few hundred bytes each
    static let lookupLimit = 500
    /// Prefixes a Canvas's lookup, so they can be forgotten together
    private static let spotify = "spotify "
    private static let tidal = "tidal "

    /// Still writes between directory trims, since clip writes already trim on every download
    static let stillTrimInterval = 16

    let directory: URL
    let missesFile: URL
    let missSaveDelay: Duration
    private let catalogue: AppleMusicCatalogue
    let canvas: SpotifyCanvas
    private let tidalCovers = TidalCovers()
    typealias Covers = [MotionShape: MotionCover]
    private typealias Answer = (key: String, covers: Covers)
    let searches = Joined<Search, Covers?>()
    let stillDownloads = Joined<StillKey, CGImage?>()
    private var spotifySession: UInt64 = 0
    private var lookups = LRUCache<String, Covers>(limit: MotionArtwork.lookupLimit)
    var misses = LRUCache<String, Date>(limit: MotionArtwork.missLimit)
    var missesLoaded = false
    var missLoadTask: Task<[String: Date], Never>?
    var missGeneration: UInt64 = 0
    var missSavedGeneration: UInt64 = 0
    var missSaveTask: Task<Void, Never>?
    var missSaving: Task<Void, Never>?
    var downloads: [URL: Download] = [:]
    var nextID: UInt64 = 0
    private var mostRecent: (name: String, file: URL)?
    private var writers = 0
    private var stillWritesSinceTrim = 0

    /// A Wi-Fi only caller can reuse a finished answer but can't join a cellular search
    struct Search: Hashable, Sendable {
        let key: String
        let cellular: Bool
        let spotifySession: UInt64?
    }

    /// Coalesces simultaneous preview still downloads while respecting cellular rules and destination file
    struct StillKey: Hashable, Sendable {
        let url: URL
        let file: URL
        let cellular: Bool
    }

    struct Download {
        /// So the old download ending can't clear one started afresh after its waiters left
        let id: UInt64
        let task: Task<URL?, Never>
        let cellular: Bool
        let canvas: Bool
        var waiters: Int
        var linger: Task<Void, Never>?
    }

    init(
        directory: URL, configDirectory: URL? = nil, storefront: String,
        missSaveDelay: Duration = MotionArtwork.missSaveDebounce
    ) {
        self.directory = directory
        missesFile = directory.appending(path: "misses.json")
        self.missSaveDelay = missSaveDelay
        let config = configDirectory ?? directory
        let legacyToken = config != directory ? directory.appending(path: "token") : nil
        let legacySpotify = config != directory ? directory.appending(path: "spotify.json") : nil
        catalogue = AppleMusicCatalogue(
            storefront: storefront,
            tokenFile: config.appending(path: "token"),
            legacyTokenFile: legacyToken
        )
        canvas = SpotifyCanvas(
            configFile: config.appending(path: "spotify.json"),
            legacyConfigFile: legacySpotify
        )
    }

    deinit {
        missSaveTask?.cancel()
        for download in downloads.values {
            download.linger?.cancel()
            download.task.cancel()
        }
    }

    // MARK: - Spotify

    public var isSignedInToSpotify: Bool {
        get async { await canvas.isSignedIn }
    }

    /// Keeps the session once Spotify takes it as signed in; throws a sentence for the user otherwise.
    public func signInToSpotify(cookie: String) async throws {
        try await canvas.signIn(cookie: cookie)
        await forgetCanvases()
    }

    public func signOutOfSpotify() async {
        await canvas.signOut()
        await forgetCanvases()
    }

    /// Answers had under another session aren't this one's
    func forgetCanvases() async {
        await ensureMissesLoaded()
        let previous = spotifySession
        spotifySession &+= 1
        for (file, download) in downloads where download.canvas { stop(file) }
        lookups.removeAll { key, _ in key.hasPrefix(Self.spotify) }
        let before = misses.count
        misses.removeAll { key, _ in key.hasPrefix(Self.spotify) }
        if misses.count != before { scheduleMissSave() }
        await searches.cancel { $0.spotifySession == previous }
    }

    // MARK: - Clips

    /// The tall shape's Canvas where it has one, else the album's Apple or Tidal cover, only a kept Canvas unless
    /// `fetching`
    public func source(_ shape: MotionShape, for track: Track, fetching: Bool, cellular: Bool) async -> MotionSource? {
        // Uploads stay off other sites, and podcast episodes have no moving covers
        guard !Task.isCancelled, !track.isUpload, !track.isEpisode else { return nil }
        if shape == .tall, let name = Self.clipName(track.id, "canvas3x4"), await canvas.isSignedIn {
            let source = MotionSource(name: name, shape: shape, track: track, canvas: true)
            if use(clip(source), for: source) { return source }
            if fetching, await covers(of: source, cellular: cellular)?[shape] != nil { return source }
        }
        return track.album.flatMap { Self.clipName($0.id, shape.rawValue) }
            .map { MotionSource(name: $0, shape: shape, track: track, canvas: false) }
    }

    /// The clip as a local MP4 file, nil when there is none or it can't be had now; each song or album is asked once
    /// a launch, and concurrent calls share one download.
    public func video(_ source: MotionSource, cellular: Bool) async -> URL? {
        guard !Task.isCancelled else { return nil }
        let file = clip(source)
        if use(file, for: source) { return file }
        let session = spotifySession
        // A caller skipped during the shared search starts no download only to stop it, and the search drops a
        // Canvas found under an older session
        guard let cover = await covers(of: source, cellular: cellular)?[source.shape], !Task.isCancelled else { return nil }
        // Another call may have finished it during the search.
        if use(file, for: source) { return file }
        let saved = await share(file, from: cover, shape: source.shape, canvas: source.canvas, cellular: cellular)
        return !source.canvas || session == spotifySession ? saved : nil
    }

    /// The clip if it is already on the phone, never the network.
    public func kept(_ source: MotionSource) -> URL? {
        let file = clip(source)
        return use(file, for: source) ? file : nil
    }

    /// The first frame, laid out before the clip lands: the kept still, else one made from the clip, else (`fetching`)
    /// the source's.
    public func still(_ source: MotionSource, fetching: Bool, cellular: Bool) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let clip = clip(source)
        let file = clip.deletingPathExtension().appendingPathExtension("jpg")
        // One that won't decode, as cut short, is made again.
        if use(file, for: source), let still = await Self.decode(file) { return still }
        guard !Task.isCancelled else { return nil }
        if use(clip, for: source) {
            beginWrite()
            defer { endWrite() }
            return await Self.still(of: clip, savingTo: file)
        }
        guard fetching, let still = await covers(of: source, cellular: cellular)?[source.shape]?.still, !Task.isCancelled else {
            return nil
        }
        return await fetchStill(still, to: file, cellular: cellular)
    }

    /// Shares one in-flight preview still download across simultaneous callers
    func fetchStill(
        _ url: URL, to file: URL, cellular: Bool,
        load: @escaping @Sendable (URL, URL, URL, Bool) async -> CGImage? = MotionArtwork.fetch
    ) async -> CGImage? {
        if cellular,
           let joined = try? await stillDownloads.runningValue(for: StillKey(url: url, file: file, cellular: false)),
           let image = joined {
            return image
        }
        guard !Task.isCancelled else { return nil }
        return try? await stillDownloads.value(for: StillKey(url: url, file: file, cellular: cellular)) { [directory] in
            await self.beginWrite()
            let image = await load(url, file, directory, cellular)
            if image != nil, await self.shouldTrimAfterStill() {
                Self.trim(directory, keeping: file)
            }
            await self.endWrite()
            return image
        }
    }

    func resetStillTrimCount() {
        stillWritesSinceTrim = 0
    }

    func shouldTrimAfterStill() -> Bool {
        stillWritesSinceTrim += 1
        guard stillWritesSinceTrim >= Self.stillTrimInterval else { return false }
        stillWritesSinceTrim = 0
        return true
    }

    /// A clip and its still are trimmed together, so one timestamp keeps both at the front
    private func use(_ file: URL, for source: MotionSource) -> Bool {
        if let recent = mostRecent, recent.name == source.name {
            let files = FileManager.default
            if files.fileExists(atPath: recent.file.path(percentEncoded: false)) {
                return recent.file == file || files.fileExists(atPath: file.path(percentEncoded: false))
            }
            // iOS cleared the file we dated, so date its partner if that's still around
            mostRecent = nil
            if recent.file == file { return false }
        }
        guard file.touch() else { return false }
        if writers == 0 { mostRecent = (source.name, file) }
        return true
    }

    /// While a clip or still is being saved off the actor, any check can change the trim order
    func beginWrite() {
        mostRecent = nil
        writers += 1
    }

    func endWrite() {
        writers -= 1
    }

    private func clip(_ source: MotionSource) -> URL {
        directory.appending(path: source.name + ".mp4")
    }

    /// A Canvas's by song, Apple's and Tidal's by album, only the ID's safe characters as YouTube supplied it
    static func clipName(_ id: String, _ kind: String) -> String? {
        let name = id.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        return name.isEmpty ? nil : "\(name)-\(kind)"
    }

    private func covers(of source: MotionSource, cellular: Bool) async -> Covers? {
        let track = source.track
        if source.canvas {
            return await lookup(Self.spotify + track.id, cellular: cellular) { [canvas] in
                await canvas.covers(
                    title: track.title, artists: track.artists.map(\.name), album: track.album?.name, duration: track.duration,
                    cellular: cellular
                )
            }
        }
        guard let album = track.album, let artist = track.artists.first?.name else { return [:] }
        let apple = await lookup(album.id, cellular: cellular) { [catalogue] in
            await catalogue.covers(album: album.name, artist: artist, cellular: cellular)
        }
        // Don't chain into Deezer and Tidal if the song was skipped during Apple's search
        guard !Task.isCancelled else { return nil }
        // Tidal's are square only, asked once Apple surely has none
        guard source.shape == .square, let apple, apple[.square] == nil else { return apple }
        return await lookupTidal(track: track.id, album: album.id, cellular: cellular) { [tidalCovers] in
            await tidalCovers.covers(
                title: track.title, artist: artist, album: album.name, duration: track.duration, cellular: cellular
            )
        }
    }

    /// A song Deezer missed says nothing about the next one, only a matched album is shared
    func lookupTidal(
        track: String, album: String, cellular: Bool,
        _ ask: @escaping @Sendable () async -> (covers: Covers, forAlbum: Bool)?
    ) async -> Covers? {
        let albumKey = Self.tidal + album
        if let known = lookups.value(for: albumKey) { return known }
        if await isMissed(albumKey) { return [:] }
        let trackKey = Self.tidal + track
        return await search(trackKey, cellular: cellular) {
            guard let answer = await ask() else { return nil }
            return (answer.forAlbum ? albumKey : trackKey, answer.covers)
        }
    }

    func lookup(_ key: String, cellular: Bool = false, _ ask: @escaping @Sendable () async -> Covers?) async -> Covers? {
        await search(key, cellular: cellular) {
            guard let covers = await ask() else { return nil }
            return (key, covers)
        }
    }

    /// A skip stops the search as soon as neither Now Playing nor the Lock Screen needs it
    private func search(_ key: String, cellular: Bool, _ ask: @escaping @Sendable () async -> Answer?) async -> Covers? {
        guard !Task.isCancelled else { return nil }
        if let existing = lookups.value(for: key) { return existing }
        let session = key.hasPrefix(Self.spotify) ? spotifySession : nil
        let search = Search(key: key, cellular: cellular, spotifySession: session)
        if await isMissed(key) { return current(search) ? [:] : nil }
        let covers = try? await searches.value(for: search) {
            await self.find(search, ask)
        }
        return current(search) ? covers : nil
    }

    private func current(_ search: Search) -> Bool {
        !Task.isCancelled && (search.spotifySession == nil || search.spotifySession == spotifySession)
    }

    private func find(_ search: Search, _ ask: @Sendable () async -> Answer?) async -> Covers? {
        guard current(search) else { return nil }
        // Someone else may have finished while we were reading the misses
        if let existing = lookups.value(for: search.key) { return existing }
        guard let (key, covers) = await ask(), current(search) else { return nil }
        // Another network or song can have found this cover while we waited
        if covers.isEmpty, let found = lookups.value(for: key), !found.isEmpty { return found }
        lookups.set(covers, for: key)
        if covers.isEmpty {
            recordLoadedMiss(key)
        } else {
            clearMiss(key)
        }
        return covers
    }
}

extension Logger {
    /// What finding and downloading moving covers did, for Console, never a URL, token or cookie
    static let motion = Logger(subsystem: "Lily", category: "motion")
}
