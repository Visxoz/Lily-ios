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

    @ObservationIgnored private var indexStorage = DownloadIndex()
    /// Replacing the index can orphan songs, finishing a wanted download cannot
    @ObservationIgnored private var needsPruning = false
    /// Begun afresh by any other change to the index, which only a whole save keeps
    @ObservationIgnored private var recent = RecentDownloads()
    /// The file may hold songs the index on disk lacks, even once `recent` begins afresh
    @ObservationIgnored private var savedApart = false
    @ObservationIgnored private var listing: DownloadListing?
    @ObservationIgnored private var progressStorage: [String: DownloadProgress] = [:]
    @ObservationIgnored private var failedStorage: [String: String] = [:]
    @ObservationIgnored private let songSlots = StripedObservation()
    @ObservationIgnored var nextWantedIndex = 0
    /// Bumped as downloads start or stop, so collection buttons update without per-step redraws
    var progressRevision = 0

    var index: DownloadIndex {
        get { indexStorage }
        set {
            let old = indexStorage
            indexStorage = newValue
            recent = RecentDownloads()
            needsPruning = true
            listing = nil
            revision += 1
            if newValue.wantedGeneration != old.wantedGeneration {
                let oldWanted = wantedIDs
                let oldCollected = collected
                let state = newValue.wantedState()
                wanted = state.wanted
                wantedIDs = state.wantedIDs
                collected = state.collected
                nextWantedIndex = 0
                let wantedDelta = oldWanted.isEmpty ? wantedIDs : wantedIDs.isEmpty ? oldWanted : wantedIDs.symmetricDifference(oldWanted)
                let collectedDelta = oldCollected.isEmpty ? collected : collected.isEmpty ? oldCollected : collected.symmetricDifference(oldCollected)
                if wantedDelta.isEmpty {
                    if !collectedDelta.isEmpty { songSlots.notify(collectedDelta) }
                } else if collectedDelta.isEmpty {
                    songSlots.notify(wantedDelta)
                } else {
                    songSlots.notify(wantedDelta.union(collectedDelta))
                }
            }
            // Direct or bulk edits to `index.songs` notify slots too, while hot-path finishes use `recordDownloadedSong`
            if newValue.songs.count != old.songs.count || newValue.songs.keys.contains(where: { old.songs[$0] == nil }) {
                songSlots.notifyAll()
            }
        }
    }
    /// Each song downloading, the map changes only as songs start and stop, a step changes just that
    /// song's box, so it redraws only the views showing that song.
    var progress: [String: DownloadProgress] {
        get { progressStorage }
        set {
            let old = progressStorage
            progressStorage = newValue
            progressRevision += 1
            songSlots.notify(old.keys)
            songSlots.notify(newValue.keys)
            syncActive()
        }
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
    /// Mobile data whatever its plan, as 5G set to allow more data isn't `metered`, for Lossless alone
    public private(set) var cellular = false
    /// Each with its short reason, tried again when the app or the network comes back.
    var failed: [String: String] {
        get { failedStorage }
        set {
            let old = failedStorage
            failedStorage = newValue
            // Once retried, a song failing again is listed again
            if !cleared.isEmpty { cleared.formIntersection(newValue.keys) }
            revision += 1
            var changed: [String] = []
            var clearedAny = false
            for (id, reason) in newValue where old[id] != reason { changed.append(id) }
            for id in old.keys where newValue[id] == nil {
                changed.append(id)
                clearedAny = true
            }
            if clearedAny { nextWantedIndex = 0 }
            if !changed.isEmpty { songSlots.notify(changed) }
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
    /// Set as the app opens or a song downloads, so the next refresh asks YouTube which playlists changed
    @ObservationIgnored var checksPlaylists = true
    /// When each playlist was last edited in Lily
    @ObservationIgnored var collectionsEdited: [Route: ContinuousClock.Instant] = [:]
    /// The serial stops a cancelled or replaced download from reporting.
    @ObservationIgnored private var active: [String: (serial: Int, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var serial = 0
    /// The phone is full, nothing more starts until something is removed or the app returns.
    @ObservationIgnored private var outOfRoom = false
    /// A pause after a network failure the system didn't report as offline.
    @ObservationIgnored private var resting: Task<Void, Never>?
    @ObservationIgnored var refreshing: Task<Void, Never>?
    /// Collection and adopted-song covers still to save offline, avoiding re-statting every cover on foreground returns
    @ObservationIgnored var collectionArtworkDue: Set<String> = []
    @ObservationIgnored var collectionArtworkActive: Set<String> = []
    @ObservationIgnored var collectionArtworkTask: Task<Void, Never>?
    @ObservationIgnored var collectionArtworkGeneration: UInt64 = 0
    /// Serialises offline artwork sweeps so an earlier `keepOnly` can never delete newly saved covers
    @ObservationIgnored private var artworkSweepTask: Task<Void, Never>?
    @ObservationIgnored private var artworkSweepPending = false
    /// Optional test seam overriding `Self.keepCovers` so unit tests stay isolated from network artwork fetches
    @ObservationIgnored var keepCoversHook: (@Sendable ([String], URL) async -> [String])?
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
    /// Finished songs are saved at most every 10 s, rather than once a song
    @ObservationIgnored private let indexSaving = Debounce(after: .seconds(10))

    @ObservationIgnored let music: any MusicService
    @ObservationIgnored let settings: SettingsStore
    @ObservationIgnored let history: LocalHistory
    @ObservationIgnored let toasts: AsyncStream<String>.Continuation
    @ObservationIgnored private let chooser: StreamChooser
    @ObservationIgnored let store: FileStore
    @ObservationIgnored let audio: AudioDownloader
    @ObservationIgnored private weak var playAudio: (any AudioOutput)?
    /// Optional test seam overriding `AudioDownloader.adoptPlayCache` so unit tests stay isolated from system Caches
    @ObservationIgnored var adoptCached: (@Sendable (String, Int64) async -> Bool)?
    @ObservationIgnored let lyrics: DownloadedLyrics
    /// A song held as the user's file is had, so never fetched while it is
    @ObservationIgnored lazy var files = YourFiles(music: music, store: store, toasts: toasts, downloads: self)
    @ObservationIgnored private nonisolated let onlineState = Mutex<Bool?>(nil)
    /// Disabled in tests so unit tests never spin up a live `NWPathMonitor` against the host network
    @ObservationIgnored var watchesNetwork = true
    @ObservationIgnored private var monitor: NWPathMonitor?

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
        let audioDirectory = store.downloads.appending(path: "Audio", directoryHint: .isDirectory)
        // Reuse the player's URLSession so playback and downloads share googlevideo connections
        if let player = playAudio as? AudioPlayer {
            audio = AudioDownloader(directory: audioDirectory, sharing: player)
        } else {
            audio = AudioDownloader(directory: audioDirectory, proxy: Proxy.apply(to:))
        }
    }

    isolated deinit {
        indexSaving.cancel()
        monitor?.cancel()
        for task in [watching, refreshing, resting, collectionArtworkTask, artworkSweepTask] { task?.cancel() }
        for download in active.values { download.task.cancel() }
    }

    /// A song that failed reads as not downloaded, so its menu offers to try again.
    public func state(of videoId: String) -> DownloadState {
        songSlots.observe(videoId)
        return currentState(of: videoId)
    }

    private func currentState(of videoId: String) -> DownloadState {
        if indexStorage.songs[videoId] != nil { return .downloaded }
        if let box = progressStorage[videoId] { return .downloading(box.fraction) }
        guard wantedIDs.contains(videoId), failedStorage[videoId] == nil else { return .none }
        return files.holds(videoId) ? .downloaded : .waiting
    }

    /// Why a wanted song couldn't download, nil unless it failed
    public func failure(of videoId: String) -> String? {
        songSlots.observe(videoId)
        return wantedIDs.contains(videoId) ? failedStorage[videoId] : nil
    }

    /// Off the failed list but still wanted, so the next automatic retry tries it with the rest
    public func clearFailure(of videoId: String) {
        guard failedStorage[videoId] != nil, cleared.insert(videoId).inserted else { return }
        revision += 1
    }

    /// Every failed song at once, as Retry on each would
    public func retryFailed() {
        download(wanted.filter { failedStorage[$0.id] != nil })
    }

    /// A song an album or playlist holds is removed with it, not on its own.
    public func canRemove(_ videoId: String) -> Bool {
        songSlots.observe(videoId)
        return wantedIDs.contains(videoId) && !collected.contains(videoId)
    }

    /// Not downloaded, on its way or played from the user's file, so failed songs are offered again
    public func offersDownload(_ videoId: String) -> Bool {
        songSlots.observe(videoId)
        // The map first, so a download's steps never redraw the caller
        return progressStorage[videoId] == nil && currentState(of: videoId) == .none && !files.holds(videoId)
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
        let retried = unique.filter { wantedIDs.contains($0.id) && failedStorage[$0.id] != nil }
        guard !fresh.isEmpty || !retried.isEmpty else { return }
        if !failedStorage.isEmpty, ids.contains(where: { failedStorage[$0] != nil }) {
            failed = failedStorage.filter { !ids.contains($0.key) }
        }
        if fresh.isEmpty {
            reconcile()
        } else {
            index.singles.insert(contentsOf: fresh.map(\.unrated), at: 0)
            changed()
            // A downloaded playlist may have gained them elsewhere
            checksPlaylists = true
            refreshIfDue()
        }
        announce(fresh + retried)
    }

    public func remove(_ track: Track) {
        remove([track])
    }

    public func remove(_ tracks: [Track]) {
        let ids = Set(tracks.map(\.id))
        var next = indexStorage
        next.singles.removeAll { ids.contains($0.id) }
        next.smart.removeAll { ids.contains($0.id) }
        index = next
        changed()
        pruneDueArtwork()
    }

    /// Smart picks come back at the next daily refresh.
    public func removeAll() {
        refreshing?.cancel()
        refreshing = nil
        var next = indexStorage
        next.singles = []
        next.collections = []
        next.smart = []
        index = next
        collectionArtworkDue.removeAll()
        collectionArtworkActive.removeAll()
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
        reconcile(saving: true, droppingSetAside: freesAside)
        guard freesAside else { return }
        let audio = audio
        Task { await audio.removeAll(except: []) }
    }

    /// Nothing downloaded or on its way, nor a set-aside index's songs, so Remove all can still free them
    public var isEmpty: Bool {
        _ = revision
        return wanted.isEmpty && indexStorage.songs.isEmpty && !(indexRead && !indexWhole)
    }

    /// Songs on the phone, nil until the index is read so an unread one never reads as none
    public var downloadedTracks: [Track]? {
        _ = revision
        guard indexRead else { return nil }
        return listing == nil ? indexStorage.songs.values.map(\.track) : latestDownloads.tracks
    }

    /// A network change or failed song redraws the page without reordering every downloaded song
    var latestDownloads: DownloadListing {
        listing?.includeArrivals(indexStorage.songs, wanted: wanted)
        if let listing { return listing }
        let ordered = DownloadListing(indexStorage.songs, wanted: wanted)
        listing = ordered
        return ordered
    }

    /// Those held as the user's files too, as the page lists them
    public var songCount: Int {
        _ = revision
        return indexStorage.songs.count + (files.files.isEmpty ? 0 : heldAsFiles.count)
    }

    public var bytes: Int64 {
        _ = revision
        return files.files.isEmpty ? downloadedBytes : bytes(with: heldAsFiles)
    }

    /// Wanted, not downloaded, and had as the user's files
    var heldAsFiles: LazyFilterSequence<[Track]> {
        wanted.lazy.filter { self.indexStorage.songs[$0.id] == nil && self.files.holds($0.id) }
    }

    private var downloadedBytes: Int64 {
        listing?.bytes ?? indexStorage.songs.values.reduce(0) { $0 + $1.stream.contentLength }
    }

    func bytes(with held: some Sequence<Track>) -> Int64 {
        downloadedBytes + held.reduce(0) { $0 + (files.files[$1.id]?.bytes ?? 0) }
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
        copies.reserveCapacity(keys.count)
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
        let removed = savedCopies.removeValue(forKey: videoId) ?? []
        let count = saved.count
        saved.removeAll { $0.id == videoId }
        if saved.count != count || !removed.isEmpty { revision += 1 }
        return removed
    }

    /// Retries failed songs and a full phone, and refreshes collections and smart picks when due.
    public func resume() {
        clearAllFailures()
        lyrics.halted = false
        outOfRoom = false
        nextWantedIndex = 0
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
        guard let song = indexStorage.songs[videoId] else { return nil }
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
        async let filesLoad: Void = files.load()
        let saved = await savedRead
        indexHeld = saved == nil
        collectionSynced = await syncedRead
        if let saved { adopt(saved) }
        await filesLoad
        await sweep()
        watchNetwork()
    }

    /// Read again on return should the index have been locked at launch
    public func loadIndex() async {
        guard indexHeld, var saved = await Self.read(store, audio), indexHeld else { return }
        // Keeps what was picked while locked, never yet written
        let (singles, routes) = (Set(saved.index.singles.map(\.id)), Set(saved.index.collections.map(\.route)))
        saved.index.singles.insert(contentsOf: indexStorage.singles.filter { !singles.contains($0.id) }, at: 0)
        saved.index.collections.insert(contentsOf: indexStorage.collections.filter { !routes.contains($0.route) }, at: 0)
        adopt(saved)
        // Joins its read, as it was likely locked too
        await files.load()
        await sweep()
        saveNow()
        resume()
    }

    private func adopt(_ saved: (index: DownloadIndex, joined: Bool, whole: Bool)) {
        indexHeld = false
        indexRead = true
        indexWhole = saved.whole
        index = saved.index
        if saved.joined { saveRecentSoon() }
        songSlots.notifyAll()
        collectionArtworkDue = Set(indexStorage.collections.compactMap(\.thumbnail))
        // Clears files left by downloads cut short, but not beside a set-aside index, whose songs are still on the phone
        if saved.whole {
            let (audio, keys) = (audio, Set(indexStorage.songs.values.map(\.key)))
            Task { await audio.removeAll(except: keys) }
        }
    }

    /// Kept for the user's files too, so swept only once both lists are read whole
    private func sweep() async {
        sweeps = indexWhole && files.whole
        await lyrics.load(keeping: sweeps ? Set(indexStorage.songs.keys).union(files.files.keys) : nil)
        letGo([])
    }

    func settingsChanged(from old: Settings, to new: Settings) {
        if old.downloadOnWiFiOnly != new.downloadOnWiFiOnly { networkChanged() }
        if !Settings.same(old.account, new.account) {
            refreshing?.cancel()
            refreshing = nil
            if new.account != nil { checksPlaylists = true }
            refreshIfDue()
        }
        if old.smartDownloads != new.smartDownloads || old.smartDownloadCount != new.smartDownloadCount {
            var next = indexStorage
            next.smartRefreshed = nil
            if !new.smartDownloads { next.smart = [] }
            index = next
            changed()
            refreshIfDue()
        }
        if old.blockedArtists != new.blockedArtists || old.blockedSongs != new.blockedSongs {
            leaveOut(Blocked(artists: new.blockedArtists, songs: new.blockedSongIDs))
        }
    }

    /// Picks now blocked go now, not at the next daily refresh
    func leaveOut(_ blocked: Blocked) {
        let kept = indexStorage.smart.leavingOut(blocked)
        guard kept.count != indexStorage.smart.count else { return }
        index.smart = kept
        changed()
    }

    // MARK: Bringing the files in line

    func changed() {
        reconcile(saving: true)
    }

    /// Cancels and deletes what is no longer wanted, then starts downloads up to the limit.
    func reconcile(saving: Bool = false, droppingSetAside: Bool = false) {
        defer { syncActive() }
        for (id, download) in active where !wantedIDs.contains(id) || files.holds(id) {
            download.task.cancel()
            active[id] = nil
            setProgress(nil, for: id)
        }
        let unwanted = needsPruning ? indexStorage.songs.values.filter { !wantedIDs.contains($0.track.id) } : []
        needsPruning = false
        if !unwanted.isEmpty {
            // The download took their play cache copies, so they no longer play offline
            let gone = Set(unwanted.map(\.track.id))
            saved.removeAll { gone.contains($0.id) }
            for id in gone { indexStorage.songs.removeValue(forKey: id) }
            listing = nil
            revision += 1
            songSlots.notify(gone)
            outOfRoom = false
            nextWantedIndex = 0
            let (audio, keys) = (audio, unwanted.map(\.key))
            Task { await audio.remove(keys) }
            letGo(Array(gone))
            pruneDueArtwork()
        }
        if saving || !unwanted.isEmpty { saveNow(droppingSetAside: droppingSetAside) }
        dropParts()
        guard canDownload, !held, !indexHeld, !outOfRoom, resting == nil else { return }
        while nextWantedIndex < wanted.count, active.count < Self.simultaneous {
            let track = wanted[nextWantedIndex]
            nextWantedIndex += 1
            if active[track.id] == nil, isDue(track.id) { start(track) }
        }
        if !collectionArtworkDue.isEmpty { keepCollectionArtwork() }
        fetchLyrics()
    }

    private func isDue(_ id: String) -> Bool {
        indexStorage.songs[id] == nil && wantedIDs.contains(id) && failedStorage[id] == nil && !files.holds(id)
    }

    /// Those of songs no longer to be fetched
    private func dropParts() {
        Task { [weak self, audio] in
            let ids = await audio.partIDs.filter { self?.isDue($0) == false }
            if !ids.isEmpty { await audio.dropParts(of: ids) }
        }
    }

    /// Wanted and downloaded songs' artwork, collections' covers, and the songs' of the user's files
    var keptArtwork: Set<String> {
        var artwork = Set<String>()
        artwork.reserveCapacity(wanted.count + indexStorage.collections.count + files.files.count)
        for track in wanted { if let art = track.thumbnail { artwork.insert(art) } }
        for song in indexStorage.songs.values { if let art = song.track.thumbnail { artwork.insert(art) } }
        for collection in indexStorage.collections { if let art = collection.thumbnail { artwork.insert(art) } }
        for file in files.files.values { if let art = file.track.thumbnail { artwork.insert(art) } }
        return artwork
    }

    /// Their kept lyrics and artwork go unless a download or the user's file still needs them
    func letGo(_ ids: [String]) {
        // Only once both lists are read, as an unread one's songs may still need them
        if !ids.isEmpty, indexWhole, files.loaded {
            lyrics.remove(ids.filter { indexStorage.songs[$0] == nil && !files.has($0) })
        }
        guard sweeps else { return }
        scheduleArtworkSweep()
    }

    /// Runs one sweep at a time, re-reading `keptArtwork` if more removals landed meanwhile
    private func scheduleArtworkSweep() {
        artworkSweepPending = true
        guard artworkSweepTask == nil else { return }
        let folder = store.downloads
        artworkSweepTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.artworkSweepPending {
                self.artworkSweepPending = false
                let artwork = self.keptArtwork
                await ImagePipeline.shared.keepOnly(artwork, in: folder)
            }
            self?.artworkSweepTask = nil
        }
    }

    private func start(_ track: Track) {
        serial += 1
        let serial = serial
        setProgress(DownloadProgress(), for: track.id)
        let (music, chooser, audio, quality, folder, playAudio, adoptCached) = (
            music, chooser, audio, settings.value.downloadQuality, store.downloads, playAudio, adoptCached
        )
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.progressed(track.id, serial, fraction) }
        }
        let task = Task { [weak self] in
            let result = await Result { () async throws -> (stream: ResolvedStream, adopted: Bool) in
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
                        try Task.checkCancellation()
                        kept.url = audio.file(for: key)
                        kept.headers = [:]
                        kept.sabr = nil
                        return (kept, true)
                    }
                }
                var stream = try await chooser.resolve(
                    videoId: track.id, wantPremium: wantPremium, signedIn: signedIn, quality: quality,
                    upload: track.isUpload, counting: false, video: track.isVideo, softSkip: true, wantTracking: false
                )
                let item = try PlayerController.audioItem(
                    id: track.id, videoId: track.id, upload: track.isUpload, stream: stream, chooser: chooser, quality: quality, signedIn: signedIn,
                    local: false
                )
                // Started after resolve succeeds so failed resolves don't fetch covers, alongside audio so the slot frees sooner
                let artwork = track.thumbnail.map { art in Task { await ImagePipeline.shared.keep(art, in: folder) } }
                defer { artwork?.cancel() }
                try await audio.download(item, progress: report)
                await artwork?.value
                try Task.checkCancellation()
                // Saved without the signed URL, the client's headers or SABR's, which the file never needs.
                stream.url = audio.file(for: item.cacheKey)
                stream.headers = [:]
                stream.sabr = nil
                return (stream, false)
            }
            self?.finished(track, serial, result)
        }
        active[track.id] = (serial, task)
    }

    private func progressed(_ id: String, _ serial: Int, _ fraction: Double) {
        // Read, not written through the map, so the step reaches only the box's own observers.
        guard active[id]?.serial == serial, let box = progressStorage[id] else { return }
        box.fraction = fraction
    }

    private func finished(_ track: Track, _ serial: Int, _ result: Result<(stream: ResolvedStream, adopted: Bool), any Error>) {
        // Cancelled, its part now held even if the song was removed meanwhile
        guard active[track.id]?.serial == serial else { return dropParts() }
        active[track.id] = nil
        setProgress(nil, for: track.id)
        switch result {
        case .success(let outcome):
            recordDownloadedSong(DownloadedSong(track: track.unrated, stream: outcome.stream, added: .now), for: track.id)
            // Adopted copies free their download slot right away, queueing their cover through the tracked artwork path
            if outcome.adopted, wantedIDs.contains(track.id), let art = track.thumbnail {
                collectionArtworkDue.insert(art)
            }
            saveRecentSoon()
            // Kept with the download, so it skips offline too
            lyrics.player?.fetchSegments(for: track)
        case .failure(AudioFailure.storage):
            if !outOfRoom { toasts.yield(String(localized: "There's no room to download more songs. Free some space and try again.")) }
            outOfRoom = true
            nextWantedIndex = 0
        case .failure(is CancellationError):
            nextWantedIndex = 0
        case .failure(let error) where Self.isNetwork(error):
            // Not the song's fault, so it isn't marked failed, everything waits for the network.
            nextWantedIndex = 0
            rest()
        case .failure(let error):
            let reason = (error as? AudioFailure)?.message ?? sentence(for: error)
            Logger.playback.info("\(track.id, privacy: .private): download failed: \(reason, privacy: .public)")
            setFailure(Self.shortReason(for: error), for: track.id)
            // The server answered without it, so not retried, yet the queue rests a minute against throttling
            if error as? AudioFailure == .download || (error as? YTMError)?.kind == .unplayable { rest() }
        }
        reconcile()
        // A song missing from the index has its file deleted at the next launch.
        if active.isEmpty { saveIfPending() }
    }

    func recordDownloadedSong(_ song: DownloadedSong, for id: String) {
        let replaced = indexStorage.songs.updateValue(song, forKey: id) != nil
        recent.songs[id] = song
        if replaced || listing?.record(song) == false { listing = nil }
        if !wantedIDs.contains(id) { needsPruning = true }
        revision += 1
        songSlots.notify(id)
    }

    private func setProgress(_ box: DownloadProgress?, for id: String) {
        guard progressStorage[id] != nil || box != nil else { return }
        progressStorage[id] = box
        progressRevision += 1
        songSlots.notify(id)
    }

    private func setFailure(_ reason: String?, for id: String) {
        guard failedStorage[id] != reason else { return }
        failedStorage[id] = reason
        if reason == nil {
            cleared.remove(id)
            nextWantedIndex = 0
        }
        revision += 1
        songSlots.notify(id)
    }

    func clearAllFailures() {
        guard !failedStorage.isEmpty else { return }
        let ids = Array(failedStorage.keys)
        failedStorage.removeAll()
        cleared.removeAll()
        nextWantedIndex = 0
        revision += 1
        songSlots.notify(ids)
    }

    /// Updated after a batch or reconcile finishes, so `isActive` never flaps between consecutive songs
    private func syncActive() {
        let activeNow = !progressStorage.isEmpty
        if isActive != activeNow { isActive = activeNow }
    }

    func saveNow(droppingSetAside: Bool = false) {
        recent = RecentDownloads()
        savedApart = false
        save(droppingSetAside: droppingSetAside)
    }

    private func saveRecentSoon() {
        if !indexSaving.isPending { indexSaving.schedule { [weak self] in self?.saveRecent() } }
    }

    /// Only the songs finished since the last whole save, as the index holds every song
    func saveRecent() {
        guard recent.songs.count <= RecentDownloads.limit else { return saveNow() }
        savedApart = true
        save()
    }

    private func save(droppingSetAside: Bool = false) {
        indexSaving.cancel()
        guard !indexHeld else { return }
        var whole = indexStorage
        whole.batch = recent.batch
        store.saveDownloads(whole, recent: recent, batch: recent.batch, droppingSetAside: droppingSetAside)
    }

    /// As downloads stop and the app leaves the screen. Whole, as versions before `downloads-recent.json` read
    /// the index alone and would delete the audio of songs it lacks.
    func saveIfPending() {
        if indexSaving.isPending || savedApart { saveNow() }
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
            nextWantedIndex = 0
            reconcile()
        }
    }

    private struct NetworkPath: Equatable, Sendable {
        let online: Bool
        let metered: Bool
        let constrained: Bool
        let cellular: Bool
    }

    private func watchNetwork() {
        guard watchesNetwork, monitor == nil else { return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        let (paths, sink) = AsyncStream.makeStream(of: NetworkPath.self, bufferingPolicy: .bufferingNewest(1))
        let last = Mutex<NetworkPath?>(nil)
        monitor.pathUpdateHandler = { path in
            let next = NetworkPath(
                online: path.status == .satisfied, metered: path.isExpensive, constrained: path.isConstrained,
                cellular: path.usesInterfaceType(.cellular)
            )
            let changed = last.withLock { previous in
                if previous == next { return false }
                previous = next
                return true
            }
            if changed { sink.yield(next) }
        }
        monitor.start(queue: DispatchQueue(label: "Lily.Downloads.network", qos: .utility))
        watching = Task { [weak self] in
            for await path in paths {
                self?.follow(online: path.online, metered: path.metered, constrained: path.constrained, cellular: path.cellular)
            }
        }
    }

    func follow(online: Bool, metered: Bool, constrained: Bool = false, cellular: Bool = false) {
        let could = canDownload
        let wasConstrained = self.constrained
        if self.online != online {
            self.online = online
            // Offline is when the list matters
            if !online { Task { [weak self] in await self?.refreshSaved() } }
        }
        if online, self.metered != metered { self.metered = metered }
        if online, self.constrained != constrained { self.constrained = constrained }
        if online, self.cellular != cellular { self.cellular = cellular }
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

    /// Stops downloads and the refresh on a network they may not use, on one they may, resumes and
    /// retries failed songs.
    private func networkChanged() {
        guard canDownload else {
            for download in active.values { download.task.cancel() }
            active.removeAll()
            if !progressStorage.isEmpty {
                let ids = Array(progressStorage.keys)
                progressStorage.removeAll()
                progressRevision += 1
                songSlots.notify(ids)
            }
            nextWantedIndex = 0
            syncActive()
            lyrics.loading?.cancel()
            collectionArtworkGeneration += 1
            collectionArtworkTask?.cancel()
            collectionArtworkTask = nil
            collectionArtworkActive.removeAll()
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

    /// Off the main actor, as the index may be large, out of backups, so songs whose files are gone are dropped.
    /// Nil while locked, and not whole beside a set-aside copy or an undecodable recent list, whose songs' audio must stay.
    @concurrent
    private static func read(
        _ store: FileStore, _ audio: AudioDownloader
    ) async -> (index: DownloadIndex, joined: Bool, whole: Bool)? {
        store.downloads.keepOutOfBackups()
        // None yet is a good read, as a phone with the user's files alone has none
        guard let status = store.readStatus(DownloadIndex.self, from: .downloads, settingAside: true) else { return nil }
        var index = status.value ?? DownloadIndex()
        var (joined, whole) = (false, !status.setAside)
        if let batch = index.batch {
            guard let saved = store.readStatus(RecentDownloads.self, from: .recentDownloads) else { return nil }
            if saved.exists, saved.value == nil { whole = false }
            if let value = saved.value, value.batch == batch {
                joined = true
                index.songs.merge(value.songs) { $1 }
            }
        }
        let names = audio.directory.fileNames()
        index.songs = index.songs.filter { names.contains($0.value.key) || audio.file(for: $0.value.key).exists }
        return (index, joined, whole)
    }
}
