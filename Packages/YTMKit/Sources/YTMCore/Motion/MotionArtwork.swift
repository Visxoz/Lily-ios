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

    let directory: URL
    let missesFile: URL
    let missSaveDelay: Duration
    private let catalogue: AppleMusicCatalogue
    let canvas: SpotifyCanvas
    private let tidalCovers = TidalCovers()
    /// By song or album, under way or answered, one that couldn't ask is dropped, so the next call asks again
    private var lookups = LRUCache<String, Task<[MotionShape: MotionCover]?, Never>>(limit: MotionArtwork.lookupLimit)
    var misses = LRUCache<String, Date>(limit: MotionArtwork.missLimit)
    var missesLoaded = false
    var missLoadTask: Task<[String: Date], Never>?
    var missGeneration: UInt64 = 0
    var missSavedGeneration: UInt64 = 0
    var missSaveTask: Task<Void, Never>?
    var missSaving: Task<Void, Never>?
    var downloads: [URL: Download] = [:]
    var nextID: UInt64 = 0

    struct Download {
        /// So the old download ending can't clear one started afresh after its waiters left
        let id: UInt64
        let task: Task<URL?, Never>
        let cellular: Bool
        let canvas: Bool
        var waiters: Int
        /// Every join, so a linger ends it only if no one joined since
        var joins = 0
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
        for key in lookups.keys where key.hasPrefix(Self.spotify) {
            lookups.peek(key)?.cancel()
        }
        lookups.removeAll { key, _ in key.hasPrefix(Self.spotify) }
        await ensureMissesLoaded()
        let before = misses.count
        misses.removeAll { key, _ in key.hasPrefix(Self.spotify) }
        if misses.count != before { scheduleMissSave() }
    }

    // MARK: - Clips

    /// The tall shape's Canvas where it has one, else the album's Apple or Tidal cover, only a kept Canvas unless
    /// `fetching`
    public func source(_ shape: MotionShape, for track: Track, fetching: Bool, cellular: Bool) async -> MotionSource? {
        // Uploads stay off other sites, and podcast episodes have no moving covers
        guard !track.isUpload, !track.isEpisode else { return nil }
        if shape == .tall, let name = Self.clipName(track.id, "canvas3x4"), await canvas.isSignedIn {
            let source = MotionSource(name: name, shape: shape, track: track, canvas: true)
            if clip(source).touch() { return source }
            if fetching, await covers(of: source, cellular: cellular)?[shape] != nil { return source }
        }
        return track.album.flatMap { Self.clipName($0.id, shape.rawValue) }
            .map { MotionSource(name: $0, shape: shape, track: track, canvas: false) }
    }

    /// The clip as a local MP4 file, nil when there is none or it can't be had now; each song or album is asked once
    /// a launch, and concurrent calls share one download.
    public func video(_ source: MotionSource, cellular: Bool) async -> URL? {
        let file = clip(source)
        if file.touch() { return file }
        // A caller skipped during the shared search starts no download only to stop it.
        guard let cover = await covers(of: source, cellular: cellular)?[source.shape], !Task.isCancelled else { return nil }
        // Another call may have finished it during the search.
        if file.touch() { return file }
        return await share(file, from: cover, shape: source.shape, canvas: source.canvas, cellular: cellular)
    }

    /// The clip if it is already on the phone, never the network.
    public func kept(_ source: MotionSource) -> URL? {
        let file = clip(source)
        return file.touch() ? file : nil
    }

    /// The first frame, laid out before the clip lands: the kept JPEG, else one made from the clip, else (`fetching`)
    /// the source's.
    public func still(_ source: MotionSource, fetching: Bool, cellular: Bool) async -> CGImage? {
        let clip = clip(source)
        let file = clip.deletingPathExtension().appendingPathExtension("jpg")
        // One that won't decode, as cut short, is made again.
        if file.touch(), let still = await Self.decode(file) { return still }
        if clip.touch() { return await Self.still(of: clip, savingTo: file) }
        guard fetching, let still = await covers(of: source, cellular: cellular)?[source.shape]?.still, !Task.isCancelled else {
            return nil
        }
        return await Self.fetch(still, to: file, in: directory, cellular: cellular)
    }

    private func clip(_ source: MotionSource) -> URL {
        directory.appending(path: source.name + ".mp4")
    }

    /// A Canvas's by song, Apple's and Tidal's by album, only the ID's safe characters as YouTube supplied it
    static func clipName(_ id: String, _ kind: String) -> String? {
        let name = id.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        return name.isEmpty ? nil : "\(name)-\(kind)"
    }

    private func covers(of source: MotionSource, cellular: Bool) async -> [MotionShape: MotionCover]? {
        let track = source.track
        if source.canvas {
            return await lookup(Self.spotify + track.id) { [canvas] in
                await canvas.covers(
                    title: track.title, artists: track.artists.map(\.name), album: track.album?.name, duration: track.duration,
                    cellular: cellular
                )
            }
        }
        guard let album = track.album, let artist = track.artists.first?.name else { return [:] }
        let apple = await lookup(album.id) { [catalogue] in await catalogue.covers(album: album.name, artist: artist, cellular: cellular) }
        // Don't chain into Deezer and Tidal if the song was skipped during Apple's search
        guard !Task.isCancelled else { return nil }
        // Tidal's are square only, asked once Apple surely has none
        guard source.shape == .square, let apple, apple[.square] == nil else { return apple }
        let albumKey = Self.tidal + album.id
        if let known = lookups.value(for: albumKey) { return await known.value }
        if await isMissed(albumKey) { return [:] }
        // Kept by song unless Deezer matched it, as a song it missed says nothing of the next one
        let trackKey = Self.tidal + track.id
        return await lookup(trackKey, persistMiss: false) { [tidalCovers] in
            let answer = await tidalCovers.covers(
                title: track.title, artist: artist, album: album.name, duration: track.duration, cellular: cellular
            )
            if let answer {
                if answer.forAlbum {
                    await self.keepAnswer(answer.covers, as: albumKey)
                } else if answer.covers.isEmpty {
                    await self.recordMiss(trackKey)
                }
            }
            return answer?.covers
        }
    }

    /// Asked once for every caller, kept for the launch unless it couldn't ask, confirmed misses persist on disk
    func lookup(
        _ key: String, persistMiss: Bool = true, _ ask: @escaping @Sendable () async -> [MotionShape: MotionCover]?
    ) async -> [MotionShape: MotionCover]? {
        if let existing = lookups.value(for: key) {
            let covers = await existing.value
            return lookups.peek(key) == existing ? covers : nil
        }
        if await isMissed(key) { return [:] }
        // Re-check after awaiting disk load in case another caller started the same lookup concurrently
        if let existing = lookups.value(for: key) {
            let covers = await existing.value
            return lookups.peek(key) == existing ? covers : nil
        }
        let task = Task { await ask() }
        lookups.set(task, for: key)
        let covers = await task.value
        // Drop results from a lookup cleared or replaced while in flight, as on Spotify sign-in or sign-out
        guard lookups.peek(key) == task else { return nil }
        if let covers {
            if covers.isEmpty {
                if persistMiss { await recordMiss(key) }
            } else {
                clearMiss(key)
            }
        } else {
            lookups.remove(key)
        }
        return covers
    }

    private func keepAnswer(_ covers: [MotionShape: MotionCover], as key: String) async {
        lookups.set(Task { covers }, for: key)
        if covers.isEmpty {
            await recordMiss(key)
        } else {
            clearMiss(key)
        }
    }
}

extension Logger {
    /// What finding and downloading moving covers did, for Console, never a URL, token or cookie
    static let motion = Logger(subsystem: "Lily", category: "motion")
}
