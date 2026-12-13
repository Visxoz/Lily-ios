import Foundation
import Network
import Observation
import os
import Synchronization
import YTMAudio
import YTMCore

/// Each song is resolved just before it downloads, as stream URLs expire. What the phone holds is worked
/// out afresh from what is wanted, so removing one thing never takes a song something else still holds.
@MainActor @Observable public final class Downloads {
    static let simultaneous = 2
    static let retryAfter = Duration.seconds(60)

    var index = DownloadIndex() {
        didSet {
            revision += 1
            // A finished song changes only `songs`, which none of these depend on.
            guard index.singles != oldValue.singles || index.collections != oldValue.collections
                || index.smart != oldValue.smart else { return }
            wanted = index.wanted
            wantedIDs = Set(wanted.map(\.id))
            collected = Set(index.collections.flatMap { $0.tracks.map(\.id) })
        }
    }
    /// Each song downloading. The map changes only as songs start and stop; a step changes just that
    /// song's box, so it redraws only the views showing that song.
    var progress: [String: DownloadProgress] = [:] {
        didSet { if isActive == progress.isEmpty { isActive.toggle() } }
    }
    /// Bumped as the index, failed songs or the user's files change, so what is worked out from them is redone only then.
    var revision = 0
    @ObservationIgnored var builtPage: (key: PageKey, page: Page?)?
    @ObservationIgnored var tallies: (revision: Int, byRoute: [Route: CollectionTally]) = (0, [:])
    /// The app asks iOS for background time while this is true. Stored rather than worked out from
    /// `progress`, so views reading it don't redraw with every step.
    public private(set) var isActive = false {
        // However downloads stop, as the background time then ends and a suspended app may be killed.
        didSet { if !isActive { saveIfPending() } }
    }
    /// Nil until the system first reports, so nothing downloads before then.
    public private(set) var online: Bool? {
        didSet {
            let value = online
            onlineState.withLock { $0 = value }
        }
    }
    /// Off the main actor, so stream resolution never waits behind main-actor work
    nonisolated var isOnline: Bool? { onlineState.withLock { $0 } }
    /// Cellular or a hotspot, for Wi-Fi only, quality and work ahead
    public private(set) var metered = false
    /// Low Data Mode, which unlike `metered` leaves quality and downloads alone
    public private(set) var constrained = false
    /// Each with its short reason, tried again when the app or the network comes back.
    var failed: [String: String] = [:] {
        didSet {
            // Once retried, a song failing again is listed again
            if !cleared.isEmpty { cleared.formIntersection(failed.keys) }
            revision += 1
        }
    }
    /// Failed songs taken off the Downloads page's list, still skipped until the next retry
    @ObservationIgnored private(set) var cleared: Set<String> = []
    /// Albums and playlists whose song lists are loading.
    var fetching: Set<Route> = []

    @ObservationIgnored private(set) var wanted: [Track] = []
    @ObservationIgnored private(set) var wantedIDs: Set<String> = []
    /// Songs in any downloaded album or playlist.
    @ObservationIgnored private var collected: Set<String> = []
    /// Songs played whole and kept in the play cache, newest play first, as they play offline
    @ObservationIgnored private(set) var saved: [Track] = []
    /// Each saved song's play-cache keys, so one can be dropped without listing the cache again
    @ObservationIgnored private var savedCopies: [String: [String]] = [:]
    /// Per-collection sync timestamps, persisted at `Downloads/collection-sync.json` so a broken playlist retries alone
    @ObservationIgnored var collectionSynced: [Route: Date] = [:]
    /// The serial stops a cancelled or replaced download from reporting.
    @ObservationIgnored private var active: [String: (serial: Int, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var serial = 0
    /// The phone is full: nothing more starts until something is removed or the app returns.
    @ObservationIgnored private var outOfRoom = false
    /// A pause after a network failure the system didn't report as offline.
    @ObservationIgnored private var resting: Task<Void, Never>?
    @ObservationIgnored var refreshing: Task<Void, Never>?
    /// Collection covers still to save offline, avoiding re-statting every cover on foreground returns
    @ObservationIgnored var collectionArtworkDue: Set<String> = []
    @ObservationIgnored var collectionArtworkTask: Task<Void, Never>?
    @ObservationIgnored var collectionArtworkGeneration: UInt64 = 0
    @ObservationIgnored private(set) var watching: Task<Void, Never>?
    /// Until the launch's own requests settle, so downloads don't slow Home or the first song.
    @ObservationIgnored private(set) var held = true
    /// So what it holds is known
    @ObservationIgnored private var indexRead = false
    /// Read with no set-aside copy beside it, whose songs' lyrics may still be on the phone
    @ObservationIgnored private var indexWhole = false
    /// Locked at launch, so saving would write an empty index over every song, and nothing downloads until it's read
    @ObservationIgnored private(set) var indexHeld = false
    /// The index and the user's files were read whole, so kept lyrics and artwork no song names may be swept
    @ObservationIgnored private var sweeps = false
    /// Finished songs save the index at most every 10 s, as it holds every song and a big download
    /// would otherwise rewrite it once a song.
    @ObservationIgnored private let indexSaving = Debounce(after: .seconds(10))

    @ObservationIgnored let music: any MusicService
    @ObservationIgnored let settings: SettingsStore
    @ObservationIgnored let history: LocalHistory
    @ObservationIgnored let toasts: AsyncStream<String>.Continuation
    @ObservationIgnored private let chooser: StreamChooser
    @ObservationIgnored let store: FileStore
    @ObservationIgnored private let audio: AudioDownloader
    @ObservationIgnored private weak var playAudio: (any AudioOutput)?
    /// Optional test seam overriding `AudioDownloader.adoptPlayCache` so unit tests stay isolated from system Caches
    @ObservationIgnored var adoptCached: (@Sendable (String, Int64) async -> Bool)?
    @ObservationIgnored let lyrics: DownloadedLyrics
    /// A song held as the user's file is had, so never fetched while it is
    @ObservationIgnored lazy var files = YourFiles(music: music, store: store, toasts: toasts, downloads: self)
    @ObservationIgnored private nonisolated let onlineState = Mutex<Bool?>(nil)
    @ObservationIgnored private let monitor = NWPathMonitor()

    init(
        music: any MusicService, chooser: StreamChooser, settings: SettingsStore, history: LocalHistory,
        store: FileStore, toasts: AsyncStream<String>.Continuation, playAudio: (any AudioOutput)? = nil
    ) {
        self.music = music
        self.chooser = chooser
        self.settings = settings
        self.history = history
        self.store = store
        self.toasts = toasts
        self.playAudio = playAudio
        lyrics = DownloadedLyrics(in: store.downloads)
        audio = AudioDownloader(directory: store.downloads.appending(path: "Audio", directoryHint: .isDirectory), proxy: Proxy.apply(to:))
    }

    isolated deinit {
        indexSaving.cancel()
        monitor.cancel()
        for task in [watching, refreshing, resting, collectionArtworkTask] { task?.cancel() }
        for download in active.values { download.task.cancel() }
    }

    /// A song that failed reads as not downloaded, so its menu offers to try again.
    public func state(of videoId: String) -> DownloadState {
        if index.songs[videoId] != nil { return .downloaded }
        if let box = progress[videoId] { return .downloading(box.fraction) }
        guard wantedIDs.contains(videoId), failed[videoId] == nil else { return .none }
        return files.holds(videoId) ? .downloaded : .waiting
    }

    /// Why a wanted song couldn't download, nil unless it failed
    public func failure(of videoId: String) -> String? {
        wantedIDs.contains(videoId) ? failed[videoId] : nil
    }

    /// Off the failed list but still wanted, so the next automatic retry tries it with the rest
    public func clearFailure(of videoId: String) {
        guard failed[videoId] != nil, cleared.insert(videoId).inserted else { return }
        revision += 1
    }

    /// Every failed song at once, as Retry on each would
    public func retryFailed() {
        download(wanted.filter { failed[$0.id] != nil })
    }

    /// A song an album or playlist holds is removed with it, not on its own.
    public func canRemove(_ videoId: String) -> Bool {
        wantedIDs.contains(videoId) && !collected.contains(videoId)
    }

    /// Not downloaded, on its way or played from the user's file, so failed songs are offered again
    public func offersDownload(_ videoId: String) -> Bool {
        // The map first, so a download's steps never redraw the caller
        progress[videoId] == nil && state(of: videoId) == .none && !files.holds(videoId)
    }

    public func download(_ track: Track) {
        download([track])
    }

    /// Saved and announced once however many are picked
    public func download(_ tracks: [Track]) {
        var ids = Set<String>()
        let unique = tracks.filter { ids.insert($0.id).inserted }
        // Chosen or retried, so a refusal within the hour is asked afresh
        for track in unique { chooser.forgetRefusal(of: track.id) }
        let fresh = unique.filter { !wantedIDs.contains($0.id) }
        let retried = unique.filter { wantedIDs.contains($0.id) && failed[$0.id] != nil }
        guard !fresh.isEmpty || !retried.isEmpty else { return }
        failed = failed.filter { !ids.contains($0.key) }
        if fresh.isEmpty {
            reconcile()
        } else {
            index.singles.insert(contentsOf: fresh, at: 0)
            changed()
        }
        announce(fresh + retried)
    }

    public func remove(_ track: Track) {
        remove([track])
    }

    public func remove(_ tracks: [Track]) {
        let ids = Set(tracks.map(\.id))
        index.singles.removeAll { ids.contains($0.id) }
        index.smart.removeAll { ids.contains($0.id) }
        changed()
    }

    /// Smart picks come back at the next daily refresh.
    public func removeAll() {
        index.singles = []
        index.collections = []
        index.smart = []
        collectionArtworkDue.removeAll()
        collectionArtworkGeneration += 1
        collectionArtworkTask?.cancel()
        collectionArtworkTask = nil
        if !collectionSynced.isEmpty {
            collectionSynced.removeAll()
            saveCollectionSync()
        }
        // A set-aside index's songs go too, so its copy, their audio and the sweeps' hold can
        let freesAside = indexRead && !indexWhole
        if freesAside {
            indexWhole = true
            sweeps = files.whole
        }
        changed()
        guard freesAside else { return }
        store.save(index, to: .downloads, droppingSetAside: true)
        let audio = audio
        Task { await audio.removeAll(except: []) }
    }

    /// Nothing downloaded or on its way, nor a set-aside index's songs, so Remove all can still free them
    public var isEmpty: Bool { wanted.isEmpty && index.songs.isEmpty && !(indexRead && !indexWhole) }

    /// Songs on the phone, nil until the index is read so an unread one never reads as none
    public var downloadedTracks: [Track]? {
        indexRead ? index.songs.values.map(\.track) : nil
    }

    /// Those held as the user's files too, as the page lists them
    public var songCount: Int { index.songs.count + heldAsFiles.count }

    public var bytes: Int64 { bytes(with: heldAsFiles) }

    /// Wanted, not downloaded, and had as the user's files
    var heldAsFiles: LazyFilterSequence<[Track]> {
        wanted.lazy.filter { self.index.songs[$0.id] == nil && self.files.holds($0.id) }
    }

    /// The downloads' and these files'
    func bytes(with held: some Sequence<Track>) -> Int64 {
        index.songs.values.reduce(0) { $0 + $1.stream.contentLength } + held.reduce(0) { $0 + (files.files[$1.id]?.bytes ?? 0) }
    }

    /// Lets downloads start, once the launch has settled.
    func release() {
        held = false
        resume()
        Task { [weak self] in await self?.refreshSaved() }
    }

    /// Lists the play cache afresh, off the main actor
    public func refreshSaved() async {
        keepSaved(await audio.playCacheKeys())
    }

    /// The cache keeps no titles, so history names its songs, keys being the video ID then the itag
    func keepSaved(_ keys: [String]) {
        var copies: [String: [String]] = [:]
        for key in keys {
            if let dash = key.lastIndex(of: "-") { copies[String(key[..<dash]), default: []].append(key) }
        }
        savedCopies = copies
        let tracks = history.history.tracks.filter { copies[$0.id] != nil }
        guard tracks != saved else { return }
        saved = tracks
        revision += 1
    }

    /// Takes a song off the saved list, handing back its play-cache keys for the player to drop
    func forgetSaved(_ videoId: String) -> [String] {
        saved.removeAll { $0.id == videoId }
        revision += 1
        return savedCopies.removeValue(forKey: videoId) ?? []
    }

    /// Retries failed songs and a full phone, and refreshes collections and smart picks when due.
    public func resume() {
        if !failed.isEmpty { failed.removeAll() }
        lyrics.halted = false
        outOfRoom = false
        resting?.cancel()
        resting = nil
        reconcile()
        refreshIfDue()
        // Once the launch has settled
        if !held {
            if !collectionArtworkDue.isEmpty { keepCollectionArtwork() }
            if !files.artworkDue.isEmpty { Task { [files] in await files.keepArtwork() } }
        }
    }

    func stream(for videoId: String) -> ResolvedStream? {
        guard let song = index.songs[videoId] else { return nil }
        var stream = song.stream
        stream.url = audio.file(for: song.key)
        return stream
    }

    /// Downloaded songs' files are, with the user's files, the only local URLs the player may open.
    func holds(_ url: URL) -> Bool {
        audio.holds(url)
    }

    /// Must finish before the player restores its song, which may be downloaded or the user's file.
    func load() async {
        async let savedRead = Self.read(store, audio)
        async let syncedRead = Self.readCollectionSync(from: collectionSyncFile)
        let saved = await savedRead
        indexHeld = saved == nil
        collectionSynced = await syncedRead
        if let saved { adopt(saved) }
        await files.load()
        await sweep()
        watchNetwork()
    }

    /// Read again on return should the index have been locked at launch
    public func loadIndex() async {
        guard indexHeld, var saved = await Self.read(store, audio), indexHeld else { return }
        // Keeps what was picked while locked, never yet written
        let (singles, routes) = (Set(saved.index.singles.map(\.id)), Set(saved.index.collections.map(\.route)))
        saved.index.singles.insert(contentsOf: index.singles.filter { !singles.contains($0.id) }, at: 0)
        saved.index.collections.insert(contentsOf: index.collections.filter { !routes.contains($0.route) }, at: 0)
        adopt(saved)
        // Joins its read, as it was likely locked too
        await files.load()
        await sweep()
        saveNow()
        resume()
    }

    private func adopt(_ saved: (index: DownloadIndex, whole: Bool)) {
        indexHeld = false
        index = saved.index
        collectionArtworkDue = Set(index.collections.compactMap(\.thumbnail))
        // Clears files left by downloads cut short, but not beside a set-aside index, whose songs are still on the phone
        if saved.whole {
            let (audio, keys) = (audio, Set(index.songs.values.map(\.key)))
            Task { await audio.removeAll(except: keys) }
        }
        indexRead = true
        indexWhole = saved.whole
    }

    /// Kept for the user's files too, so swept only once both lists are read whole
    private func sweep() async {
        sweeps = indexWhole && files.whole
        await lyrics.load(keeping: sweeps ? Set(index.songs.keys).union(files.files.keys) : nil)
        letGo([])
    }

    func settingsChanged(from old: Settings, to new: Settings) {
        if old.downloadOnWiFiOnly != new.downloadOnWiFiOnly { networkChanged() }
        if old.smartDownloads != new.smartDownloads || old.smartDownloadCount != new.smartDownloadCount {
            index.smartRefreshed = nil
            if !new.smartDownloads { index.smart = [] }
            changed()
            refreshIfDue()
        }
        if old.blockedArtists != new.blockedArtists || old.blockedSongs != new.blockedSongs {
            leaveOut(Blocked(artists: new.blockedArtists, songs: new.blockedSongIDs))
        }
    }

    /// Picks now blocked go now, not at the next daily refresh
    func leaveOut(_ blocked: Blocked) {
        let kept = index.smart.leavingOut(blocked)
        guard kept.count != index.smart.count else { return }
        index.smart = kept
        changed()
    }

    // MARK: Bringing the files in line

    func changed() {
        reconcile(saving: true)
    }

    /// Cancels and deletes what is no longer wanted, then starts downloads up to the limit.
    func reconcile(saving: Bool = false) {
        for (id, download) in active where !wantedIDs.contains(id) || files.holds(id) {
            download.task.cancel()
            active[id] = nil
            progress[id] = nil
        }
        let unwanted = index.songs.values.filter { !wantedIDs.contains($0.track.id) }
        if !unwanted.isEmpty {
            // The download took their play cache copies, so they no longer play offline
            let gone = Set(unwanted.map(\.track.id))
            saved.removeAll { gone.contains($0.id) }
            index.songs = index.songs.filter { wantedIDs.contains($0.key) }
            outOfRoom = false
            let (audio, keys) = (audio, unwanted.map(\.key))
            Task { await audio.remove(keys) }
            letGo(unwanted.map(\.track.id))
        }
        if saving || !unwanted.isEmpty { saveNow() }
        guard canDownload, !held, !indexHeld, !outOfRoom, resting == nil else { return }
        for track in wanted {
            guard active.count < Self.simultaneous else { break }
            if index.songs[track.id] == nil, active[track.id] == nil, failed[track.id] == nil, !files.holds(track.id) { start(track) }
        }
        fetchLyrics()
    }

    /// Wanted and downloaded songs' artwork, collections' covers, and the songs' of the user's files
    var keptArtwork: Set<String> {
        Set(
            wanted.compactMap(\.thumbnail) + index.songs.values.compactMap(\.track.thumbnail)
                + index.collections.compactMap(\.thumbnail) + files.files.values.compactMap(\.track.thumbnail)
        )
    }

    /// Their kept lyrics and artwork go unless a download or the user's file still needs them
    func letGo(_ ids: [String]) {
        // Only once both lists are read, as an unread one's songs may still need them
        if indexWhole, files.loaded { lyrics.remove(ids.filter { index.songs[$0] == nil && !files.has($0) }) }
        guard sweeps else { return }
        let (artwork, folder) = (keptArtwork, store.downloads)
        Task { await ImagePipeline.shared.keepOnly(artwork, in: folder) }
    }

    private func start(_ track: Track) {
        serial += 1
        let serial = serial
        progress[track.id] = DownloadProgress()
        let (music, chooser, audio, quality, folder, playAudio, adoptCached) = (
            music, chooser, audio, settings.value.downloadQuality, store.downloads, playAudio, adoptCached
        )
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.progressed(track.id, serial, fraction) }
        }
        let task = Task { [weak self] in
            let result = await Result { () async throws -> ResolvedStream in
                // Alongside the song rather than after it, so the slot frees sooner.
                let artwork = Task { if let art = track.thumbnail { await ImagePipeline.shared.keep(art, in: folder) } }
                defer { artwork.cancel() }
                let signedIn = await music.isSignedIn
                let wantPremium = signedIn && quality == .high && !track.isVideo
                let premiumCopy = wantPremium && (track.isUpload || chooser.status != .notPremium)
                // Adopt a complete play-cache copy before calling `/player` so replays save both metadata and audio bytes
                let copies = await PlayerController.cachedStreams(track.id, in: playAudio)
                if var kept = copies.first(where: { $0.asked.map { PlayerController.serves($0, quality: quality, premiumPath: premiumCopy) } == true }) {
                    try Task.checkCancellation()
                    let key = DownloadedSong.key(videoId: track.id, itag: kept.itag)
                    let adopted = if let adoptCached {
                        await adoptCached(key, kept.contentLength)
                    } else {
                        await audio.adoptPlayCache(cacheKey: key, contentLength: kept.contentLength)
                    }
                    if adopted {
                        await artwork.value
                        try Task.checkCancellation()
                        kept.url = audio.file(for: key)
                        kept.headers = [:]
                        kept.sabr = nil
                        return kept
                    }
                }
                var stream = try await chooser.resolve(
                    videoId: track.id, wantPremium: wantPremium, signedIn: signedIn, quality: quality,
                    upload: track.isUpload, counting: false, video: track.isVideo, softSkip: true
                )
                let item = try PlayerController.audioItem(
                    id: track.id, videoId: track.id, upload: track.isUpload, stream: stream, chooser: chooser, quality: quality, signedIn: signedIn,
                    local: false
                )
                try await audio.download(item, progress: report)
                await artwork.value
                try Task.checkCancellation()
                // Saved without the signed URL, the client's headers or SABR's, which the file never needs.
                stream.url = audio.file(for: item.cacheKey)
                stream.headers = [:]
                stream.sabr = nil
                return stream
            }
            self?.finished(track, serial, result)
        }
        active[track.id] = (serial, task)
    }

    private func progressed(_ id: String, _ serial: Int, _ fraction: Double) {
        // Read, not written through the map, so the step reaches only the box's own observers.
        guard active[id]?.serial == serial, let box = progress[id] else { return }
        box.fraction = fraction
    }

    private func finished(_ track: Track, _ serial: Int, _ result: Result<ResolvedStream, any Error>) {
        guard active[track.id]?.serial == serial else { return }
        active[track.id] = nil
        progress[track.id] = nil
        switch result {
        case .success(let stream):
            index.songs[track.id] = DownloadedSong(track: track, stream: stream, added: .now)
            if !indexSaving.isPending { indexSaving.schedule { [weak self] in self?.saveNow() } }
            // Kept with the download, so it skips offline too
            lyrics.player?.fetchSegments(for: track)
        case .failure(AudioFailure.storage):
            if !outOfRoom { toasts.yield(String(localized: "There's no room to download more songs. Free some space and try again.")) }
            outOfRoom = true
        case .failure(is CancellationError):
            break
        case .failure(let error) where Self.isNetwork(error):
            // Not the song's fault, so it isn't marked failed; everything waits for the network.
            rest()
        case .failure(let error):
            let reason = (error as? AudioFailure)?.message ?? sentence(for: error)
            Logger.playback.info("\(track.id, privacy: .public): download failed: \(reason, privacy: .public)")
            failed[track.id] = Self.shortReason(for: error)
            // The server answered without it, so not retried, yet the queue rests a minute against throttling
            if error as? AudioFailure == .download || (error as? YTMError)?.kind == .unplayable { rest() }
        }
        reconcile()
        // A song missing from the index has its file deleted at the next launch.
        if active.isEmpty { saveIfPending() }
    }

    func saveNow() {
        indexSaving.cancel()
        guard !indexHeld else { return }
        store.save(index, to: .downloads)
    }

    /// As downloads stop and the app leaves the screen.
    func saveIfPending() {
        indexSaving.flush(saveNow)
    }

    nonisolated static func isNetwork(_ error: any Error) -> Bool {
        error is URLError || (error as? YTMError)?.kind == .network || error as? AudioFailure == .dropped
    }

    /// A few words for the Downloads page. Network and storage failures never land here, as they pause the whole queue.
    nonisolated static func shortReason(for error: any Error) -> String {
        switch (error as? AudioFailure, (error as? YTMError)?.kind) {
        case (.refused?, _), (_, .refused?): String(localized: "Refused by YouTube")
        case (.download?, _): String(localized: "YouTube sent no audio")
        case (.unsupported?, _): String(localized: "Format not supported")
        case (.damaged?, _), (.silent?, _): String(localized: "Damaged file")
        case (_, .unplayable?), (_, .unavailable?), (_, .notFound?): String(localized: "Not available")
        case (_, .notSignedIn?): String(localized: "Needs sign-in")
        default: String(localized: "Something went wrong")
        }
    }

    // MARK: The network

    var canDownload: Bool {
        online == true && !(metered && settings.value.downloadOnWiFiOnly)
    }

    private func rest() {
        guard resting == nil else { return }
        resting = Task { [weak self] in
            try? await Task.sleep(for: Self.retryAfter)
            guard let self, !Task.isCancelled else { return }
            resting = nil
            reconcile()
        }
    }

    private func watchNetwork() {
        let (paths, sink) = AsyncStream.makeStream(
            of: (online: Bool, metered: Bool, constrained: Bool).self, bufferingPolicy: .bufferingNewest(1)
        )
        monitor.pathUpdateHandler = {
            sink.yield((online: $0.status == .satisfied, metered: $0.isExpensive, constrained: $0.isConstrained))
        }
        monitor.start(queue: DispatchQueue(label: "Lily.Downloads.network", qos: .utility))
        watching = Task { [weak self] in
            for await path in paths {
                self?.follow(online: path.online, metered: path.metered, constrained: path.constrained)
            }
        }
    }

    func follow(online: Bool, metered: Bool, constrained: Bool = false) {
        let could = canDownload
        let wasConstrained = self.constrained
        if self.online != online {
            self.online = online
            // Offline is when the list matters
            if !online { Task { [weak self] in await self?.refreshSaved() } }
        }
        if online, self.metered != metered { self.metered = metered }
        if online, self.constrained != constrained { self.constrained = constrained }
        if canDownload != could {
            networkChanged()
        } else if self.constrained != wasConstrained {
            if self.constrained {
                lyrics.loading?.cancel()
            } else {
                reconcile()
            }
        }
    }

    /// Stops downloads and the refresh on a network they may not use; on one they may, resumes and
    /// retries failed songs.
    private func networkChanged() {
        guard canDownload else {
            for download in active.values { download.task.cancel() }
            active.removeAll()
            progress.removeAll()
            lyrics.loading?.cancel()
            collectionArtworkGeneration += 1
            collectionArtworkTask?.cancel()
            collectionArtworkTask = nil
            refreshing?.cancel()
            refreshing = nil
            return
        }
        resume()
    }

    func announce(_ title: String) {
        let message = if canDownload {
            String(localized: "Downloading “\(title)”")
        } else if online == true {
            String(localized: "“\(title)” will download over Wi-Fi")
        } else {
            String(localized: "“\(title)” will download once you're online")
        }
        toasts.yield(message)
    }

    /// One song by name, several by count
    private func announce(_ tracks: [Track]) {
        if tracks.count == 1, let track = tracks.first { return announce(track.title) }
        let count = tracks.count
        let message = if canDownload {
            String(localized: "Downloading \(count) songs")
        } else if online == true {
            String(localized: "\(count) songs will download over Wi-Fi")
        } else {
            String(localized: "\(count) songs will download once you're online")
        }
        toasts.yield(message)
    }

    /// Off the main actor, as the index may be large; out of backups, so songs whose files are gone are dropped.
    /// Nil while locked, and not whole beside a set-aside copy, whose songs' audio must stay.
    @concurrent
    private static func read(_ store: FileStore, _ audio: AudioDownloader) async -> (index: DownloadIndex, whole: Bool)? {
        store.downloads.keepOutOfBackups()
        // None yet is a good read, as a phone with the user's files alone has none
        guard var index = store.loadSettingAside(DownloadIndex.self, from: .downloads, or: DownloadIndex()) else { return nil }
        index.songs = index.songs.filter { audio.file(for: $0.value.key).exists }
        return (index, !store.isSetAside(.downloads))
    }
}
