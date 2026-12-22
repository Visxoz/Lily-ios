import Observation
import SwiftUI
import YTMAudio
import YTMCore
import YTMPlayback

/// Everything here runs on the main actor, the services do their work off it
@Observable
final class AppModel {
    static let toastFor: Duration = .seconds(5)
    /// After the launch's first page has had the network.
    static let renewSignInAfter: Duration = .seconds(10)
    /// After Home's first page, so downloads and their daily sync don't share the network with its other pages and art.
    static let downloadsAfterHome: Duration = .seconds(4)
    /// Less often than an open YouTube tab, as a cookie found stale is renewed when YouTube answers signed out.
    static let renewSignInEvery: Duration = .seconds(60 * 60)
    /// The least time between cookie checks, after one that didn't find the cookie rejected.
    static let signInRecheckAfter: Duration = .seconds(10 * 60)
    /// How long music plays on in the background before the artwork cache shrinks, as Windows waits once minimised.
    static let trimArtworkAfter: Duration = .seconds(60)

    let api: YTMusic
    let player: PlayerController
    let audio: AudioPlayer
    let settings: SettingsStore
    let history: LocalHistory
    /// Playlists and saved albums for when signed out, kept through sign-ins
    let locals: LocalLibraryStore

    var tab: AppTab = .home {
        didSet { if tab == .search, oldValue != .search { searchedFrom = oldValue } }
    }
    /// Search's shrunk bar shows it on the left, as other tabs show their own
    private(set) var searchedFrom: AppTab = .home
    var sheet: AppSheet? {
        // Else Now Playing would reopen with its picker or lyric card
        didSet {
            let opening = sheet == .nowPlaying
            if nowPlayingOpening != opening { nowPlayingOpening = opening }
            guard !opening else { return }
            if nowPlayingSheet != nil { nowPlayingSheet = nil }
            if lyricShare != nil { lyricShare = nil }
        }
    }
    /// Now Playing has been asked to open, kept apart from `sheet` so other sheets never redraw `PastEdges`
    private(set) var nowPlayingOpening = false
    /// Now Playing is on screen or still zooming away, while pages fill past their edges (`PastEdges`).
    var nowPlayingShown = false
    /// The whole lyrics are on screen, not just the line under the title, for `KeepScreenOn`
    var lyricsShown = false
    /// Replay Story is covering the tabs, so their clocks rest behind it
    var storyShown = false
    /// Its slides are moving on by themselves, for `KeepScreenOn`
    var storyRunning = false
    /// iPhone Duo, which Settings offers fold to scrub on.
    var hasHinge = false
    /// A sheet opened from Now Playing, shown over it so its open panel stays
    var nowPlayingSheet: AppSheet?
    /// The lyric card being made from Now Playing, shown over it likewise
    var lyricShare: LyricShare?
    /// Your files' pick being read, which may download from iCloud, here so leaving the screen keeps its Cancel
    var openingFiles: Task<Void, Never>?
    /// Song files on their way to the account's uploads, here so leaving the page keeps its Cancel
    var uploading: UploadBatch?
    /// Counts uploads given time to process, so an upload page on screen loads afresh
    var uploadsSent = 0
    /// Search's field is in use, its choices over the results, whether or not the keyboard is still up
    var isSearching = false
    /// Search's keyboard is up, so the mini player and tab bar step aside rather than ride above it
    var searchKeyboardUp = false
    /// From a quick action, Siri or Shortcuts, empty to open the field alone
    var requestedSearch: String?
    /// The last session is restored, which quick actions and intents wait for
    private(set) var isRestored = false
    /// Quick actions, links and intents waiting on the restore, so the launch knows one is on its way
    @ObservationIgnored var pendingActions = 0

    /// A stored sign-in cookie counts, so pages load without waiting for YouTube to confirm it.
    private(set) var isSignedIn = false
    private(set) var account: Account?
    /// The login they were fetched for, so Settings never offers another login's channels
    var channels: (login: UUID, list: [AccountChannel])?
    @ObservationIgnored var channelsLoad: Task<Void, Never>?
    /// Bumped whenever the account changes, so the last account's results are dropped. Zero until the stored sign-in
    /// is read, before which only Home's launch request loads, taken over by Home's first load in its generation.
    private(set) var accountGeneration = 0
    private(set) var pageGeneration = 0
    /// Signed-in Home's mood chips, kept from its feed so they stay over a mood's
    var homeChips: [HomeChip] = []
    /// The mood chip Home shows the feed of, by its params, nil for Home's own
    var homeMood: String?

    private(set) var theme: Theme
    /// The window's appearance, which is the phone's whenever the System look is on.
    var appearance = ColorScheme.dark
    /// Whether any track is queued, mirrored so TabRoot doesn't redraw every tab on each song change
    private(set) var hasCurrent = false
    /// The account's pins, kept apart from the settings so only the views showing pins redraw as they change.
    private(set) var pinned: [Card] = []
    /// Lookup keys for `pinned`, so `isPinned` is O(1)
    private(set) var pinnedKeys: Set<PinKey> = []
    /// The account's playlist folders, kept apart likewise
    private(set) var folders: [PlaylistFolder] = []
    /// The IDs of the playlists in them, which Library leaves out
    private(set) var filed: Set<String> = []
    /// Artists blocked, kept apart from the settings for the same reason.
    private(set) var blocked: [ArtistRef] = []
    /// Lookup index for `blocked`, so `isBlocked` is O(1)
    private(set) var blockedIndex = ArtistIndex()
    /// Songs blocked, kept apart likewise
    private(set) var blockedSongs: [Card] = []
    /// Their IDs, so a row's check is a lookup
    private(set) var blockedSongIDs: Set<String> = []
    /// Whether AI music blocking is on, kept apart so menus don't watch all settings
    private(set) var blockAI = Settings().blockAI
    /// Artists spared from the AI list, kept apart likewise
    private(set) var sparedArtists: [ArtistRef] = []
    /// Lookup index for `sparedArtists`, so `isSpared` is O(1)
    private(set) var sparedIndex = ArtistIndex()
    /// Tiles taken off Speed dial, kept apart likewise
    private(set) var hiddenTiles: [Card] = []
    /// Their IDs, so Home's filter is a lookup
    private(set) var hiddenFromSpeedDial: Set<String> = []
    /// Explicit songs leave pages, kept apart likewise
    private(set) var hidesExplicit = false
    /// Whether artist pages lead with albums, kept apart likewise
    private(set) var albumsByArtist = false
    /// Library's orders, kept apart likewise
    private(set) var librarySorts: [LibraryList: LibrarySort] = [:]
    /// Library's flipped lists, kept apart likewise
    private(set) var libraryReversed: Set<LibraryList> = []
    /// Playlists' and albums' song orders, kept apart likewise
    private(set) var listSorts: [ListSort] = []
    /// Keyed by playlist or album ID, so `listSort(on:)` is O(1)
    private(set) var listSortByID: [String: ListSort] = [:]
    /// Layout of Library, kept apart likewise
    private(set) var libraryLayout = LibraryLayout.grid
    /// Shows listed oldest first, kept apart likewise
    private(set) var oldestFirstShows: Set<String> = []
    /// Shows' pages leave out episodes listened to, kept apart likewise
    private(set) var hidesListened = false
    /// Shows and episodes leave Home, Library and search, kept apart likewise
    private(set) var hidesPodcasts = false
    /// Whose new releases Explore shows, kept apart likewise
    private(set) var newReleases = NewReleases.everyone
    /// The account's Library artists, read once a session while new releases keep to them, and again after an edit
    private(set) var libraryArtists: LibraryArtists?
    /// Bumped by an edit that may change them, so a page showing them reads them again
    private(set) var artistsAsked = 0
    /// This account's Release Radar, read from disk then refreshed where shown
    private(set) var releaseRadar: ReleaseRadar?
    /// A refresh has finished for this account, and whether the last found YouTube unreachable
    private(set) var radarRead = false
    private(set) var radarOffline = false
    /// Kept apart likewise, so shuffle or mute don't redraw the player
    private(set) var playerButtons = Settings().playerButtons
    /// Likewise, as every song row reads them
    private(set) var swipes = (left: Settings().swipeLeft, right: Settings().swipeRight)
    /// Kept apart from Settings so Now Playing and KeepScreenOn don't watch unrelated edits
    private(set) var keepScreenOn = Settings().keepScreenOn
    private(set) var showsTimeRemaining = Settings().showsTimeRemaining
    private(set) var muted = Settings().muted
    private(set) var lyricsRomanisation = Settings().lyricsRomanisation
    private(set) var lyricsTranslation = Settings().lyricsTranslation
    private(set) var lyricPeek = Settings().lyricPeek
    private(set) var youtubeHistory = Settings().youtubeHistory
    private(set) var showsHomeChips = Settings().showsHomeChips
    private(set) var shuffle = Settings().shuffle
    private(set) var repeatMode = Settings().repeatMode
    private(set) var ratingButtons = Settings().ratingButtons
    private(set) var automix = Settings().automix
    private(set) var foldToScrub = Settings().foldToScrub
    private(set) var usesArtworkAccent = Settings().accent == .artwork
    /// Counts playlists put in Library's cached pages, so a Library page on screen, as under Now Playing, shows one.
    var playlistsAdded = 0
    private(set) var artwork: ArtworkColours?
    @ObservationIgnored private var artworkURL: String?
    private(set) var toast: Toast?
    /// GitHub has a newer release, looked for once a launch.
    private(set) var hasUpdate = false
    /// Signed-in Discord account and gateway state, observed only by Settings
    var discordUser: DiscordUser?
    var discordState = DiscordConnectionState.signedOut
    var discordConnecting = false
    var discordSigningOut = false
    /// Kept apart from Settings so unrelated edits don't wake Discord observation
    private(set) var discordPreferences = DiscordPreferences(settings: Settings())

    @ObservationIgnored private let home = TabNavigation()
    @ObservationIgnored private let explore = TabNavigation()
    @ObservationIgnored private let library = TabNavigation()
    @ObservationIgnored private let played = TabNavigation()
    @ObservationIgnored private let search = TabNavigation()
    @ObservationIgnored var pageCache: [Route: CachedPage] = [:]
    /// Short-lived History copy keyed by play and edit counts so rapid tab switches skip refetching
    @ObservationIgnored var historyCache: (page: Page, presentations: Int, plays: UInt64, edits: Int, fetchedAt: ContinuousClock.Instant)?
    /// Monotonic counter stamped on every cache insert or edit
    @ObservationIgnored var pageVersion: UInt64 = 0
    /// Shared by every screen asking for the same route.
    @ObservationIgnored var pageLoads: [Route: Task<Page, any Error>] = [:]
    /// Expired pages being fetched whole, shared by every screen showing the copy.
    @ObservationIgnored var pageRefreshes: [Route: Task<Page?, Never>] = [:]
    /// Bumped by each edit to a page, by its route, so a load asked for before one never puts back what it changed.
    @ObservationIgnored var pageEdits: [Route: Int] = [:]
    /// Bumped by each save or subscribe shown, by the route of its page, so a copy fetched before one keeps what it set.
    @ObservationIgnored var libraryRevisions: [Route: Int] = [:]
    /// What a save, subscribe or delete under way changes, so a second press is ignored, observed as Delete playlist
    /// and Delete from uploads hide meanwhile
    var libraryEdits: Set<String> = []
    /// Whether the playing song is in the library, by the account generation it was asked in
    var songLibrary: (id: String, generation: Int, library: SongLibrary)?
    /// When `songLibrary` was last read, kept unobserved so expiring it redraws nothing
    @ObservationIgnored var songLibraryAt: ContinuousClock.Instant?
    /// Set while a playlist export fetches and writes, so a second tap is ignored
    var exportingPlaylist = false
    @ObservationIgnored private var homeDeferred = false
    /// First-screen Home artwork prefetch, cancelled on background or page drop
    @ObservationIgnored var homeArtPrefetch: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// Edits waiting out their Undo, each with its auto-send timer and pages whose load would bring back what they took
    @ObservationIgnored var heldEdits: [UUID: (routes: Set<Route>, timer: Task<Void, Never>, send: () async -> Void)] = [:]
    /// The held edit whose Undo the toast offers, nil once another shows
    @ObservationIgnored var toastEdit: UUID?
    /// Held edits sent and not yet answered, which page loads and account changes wait on and `heldTime` lasts out
    @ObservationIgnored var editSends: [UUID: (routes: Set<Route>, task: Task<Void, Never>)] = [:]
    /// Each scrobbling service's wait to connect, which outlives Settings.
    var scrobbleWaits: [ObjectIdentifier: Task<Void, Never>] = [:]
    @ObservationIgnored private var transferTime = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored var heldTime = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var authFlushTime = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var artworkTrim: Task<Void, Never>?
    @ObservationIgnored private var renewal: Task<Void, Never>?
    @ObservationIgnored private var needsLockedStoreRetry = true
    @ObservationIgnored private var lockedStoreReload: Task<Void, Never>?
    @ObservationIgnored private var artistsRead: Task<Void, Never>?
    @ObservationIgnored private var artistsReadFor = -1
    /// Bumped when a rating or saved album may change the songs' artists, a follow never does
    @ObservationIgnored var songsAsked = 0
    @ObservationIgnored private var songsReadFor = -1
    @ObservationIgnored private var radarRefresh: Task<Void, Never>?
    @ObservationIgnored private var radarFor = -1
    @ObservationIgnored private var radarRefreshedAt: (at: ContinuousClock.Instant, artistsAsked: Int)?
    /// The widget's last song, its writes so far, and the seeks and song showings it has taken in
    @ObservationIgnored var widgetShown: NowPlayingSnapshot?
    @ObservationIgnored var widgetWrites = 0
    @ObservationIgnored var widgetArtworkAllowed = false
    @ObservationIgnored var widgetNeedsRefresh = false
    @ObservationIgnored var widgetSeeks = 0
    @ObservationIgnored var widgetSong = 0
    @ObservationIgnored var widgetDebounce: Task<Void, Never>?
    /// A seek the engine's clock may not show yet, and when it was seen
    @ObservationIgnored var widgetSeek: (to: Double, at: ContinuousClock.Instant)?
    @ObservationIgnored var discordBackgroundTask = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored var discordSceneTask: Task<Void, Never>?
    @ObservationIgnored var discordControlTask: Task<Void, Never>?
    @ObservationIgnored var discordSignInTask: Task<Void, Never>?
    @ObservationIgnored var discordAuthGeneration: UInt64 = 0
    @ObservationIgnored var discordInBackground = false
    @ObservationIgnored var discordListenersAttached = false
    @ObservationIgnored var discordHasPlayed = false
    @ObservationIgnored var discordSettingsVisible = false

    init() {
        let api = YTMusic.shared
        // A request from Siri or a widget can play a whole queue without ever showing Home
        homeDeferred = UIApplication.shared.applicationState == .background
        self.api = api
        settings = .shared
        history = .shared
        locals = .shared
        audio = AudioPlayer(proxy: Proxy.apply(to:))
        player = PlayerController(api: api, settings: settings, history: history, audio: audio)
        theme = Theme(settings: settings.value, artworkAccent: nil, system: .dark)
        // Here, for the app's life: a view's task would end with a scene teardown, and the one-consumer stream with it.
        Task { [weak self, toasts = player.toasts] in
            for await message in toasts { self?.showToast("\(message)") }
        }
        Task { [weak self, skips = player.segmentSkips] in
            for await skipped in skips {
                guard let self else { return }
                showToast(skipped.category.skippedMessage, undo: skipped.undoable ? { [player] in player.undoSkip(skipped) } : nil)
            }
        }
    }

    func showDeferredHome() {
        guard homeDeferred else { return }
        homeDeferred = false
        // If the account is still opening, start() will pick this up
        if accountGeneration > 0 { _ = warmHome() }
    }

    private func warmHome() -> Task<Page, any Error>? {
        guard tab == .home, pageCache[.home] == nil, UIApplication.shared.applicationState != .background else { return nil }
        let load = Task { try await fetchPage(.home) }
        // The public charts can load alongside the player
        return isSignedIn ? load : nil
    }

    /// A page can finish loading after we've left the app
    var skipsPrefetch: Bool {
        player.downloads.online != true || player.downloads.metered || player.downloads.constrained
            || player.savingPower || UIApplication.shared.applicationState == .background
    }

    /// Signed in, Home's feed is asked for at once and the launch's other requests wait for it (two seconds at most).
    func start() async {
        // Registered synchronously at launch so early song taps never miss pass renewal
        LyricsHub.useCheck { await PassCheck.run(.lyrics) }
        // Only Lossless puts a tap on a card, lyrics stay out of sight
        Monochrome.useCheck { [weak self] in await PassCheck.run(.monochrome, over: self) } clear: { PassCheck.forget(.monochrome) }
        guard (try? await GoogleAuth.waitForUnlock()) != nil else { return }
        Task { [weak self] in await self?.loadSettings() }
        let signedIn = await api.auth.isSignedIn
        if isSignedIn != signedIn { isSignedIn = signedIn }
        Task { [locals] in await locals.load() }
        // Before the load, which belongs to the generation it starts in.
        accountGeneration += 1
        pageGeneration += 1
        // Read from here, once the sign-in is known, an answer that came before waits in the stream
        Task { [weak self, lost = api.auth.signInLost] in
            for await _ in lost { await self?.checkSignIn() }
        }
        renewSignInWhenDue(after: Self.renewSignInAfter)
        let home = homeDeferred ? nil : warmHome()
        if isSignedIn { Task { await showLastRun() } }
        let homeSettled = Task { await Self.settled(home, within: .seconds(2)) }
        // The player's warm-up handles Premium once Home has had a head start
        await player.start(
            after: { await homeSettled.value },
            // Signed out, Home is the charts, with no more pages behind them.
            downloadsAfter: { if home != nil { try? await Task.sleep(for: Self.downloadsAfterHome) } }
        )
        setHasCurrent(player.current != nil)
        isRestored = true
        // Read in the same turn, before a waiting action, link or Spotlight item wakes and finishes, not for a Siri launch
        let quiet = UIApplication.shared.applicationState != .background && pendingActions == 0
        if settings.value.resumeOnOpen, quiet, !player.isPlaying, player.jam == nil {
            player.setPaused(false)
        }
        // Only now, as before the restore there is no song and the widget would be cleared on every launch
        Task { await feedWidget() }
        Task { await startDiscord() }
        // Before the update check, which would replace the cached notes with the newest release's
        await showWhatsNew(quiet: quiet)
        await homeSettled.value
        Task { await warmHistory() }
        async let accountRefresh: Void = refreshAccount()
        async let updateCheck = AppRelease.hasUpdate()
        _ = await accountRefresh
        let update = await updateCheck
        if hasUpdate != update { hasUpdate = update }
    }

    func setHasCurrent(_ active: Bool) {
        if hasCurrent != active { hasCurrent = active }
    }

    /// Retries stores that could not be read while locked at launch, skipping once unlocked and loaded
    func reloadLockedStoresIfNeeded() {
        guard needsLockedStoreRetry, UIApplication.shared.isProtectedDataAvailable, lockedStoreReload == nil else { return }
        lockedStoreReload = Task { [weak self] in
            guard let self else { return }
            defer { lockedStoreReload = nil }
            async let settingsLoad: Void = loadSettingsIfNeeded()
            async let replayLoad: Void = player.replay.load()
            async let historyLoad: Void = history.load()
            async let filesLoad: Void = player.files.load()
            async let downloadsLoad: Void = player.downloads.loadIndex()
            async let episodesLoad: Void = player.loadEpisodes()
            async let lyricsLoad: Void = player.loadLyricsPicks()
            async let automixLoad: Void = player.loadAutomix()
            async let segmentsLoad: Void = player.loadSegments()
            async let versionsLoad: Void = player.loadVersionPicks()
            _ = await (settingsLoad, replayLoad, historyLoad, filesLoad, downloadsLoad, episodesLoad, lyricsLoad, automixLoad, segmentsLoad, versionsLoad)
            if UIApplication.shared.isProtectedDataAvailable, settings.isLoaded, history.isLoaded {
                needsLockedStoreRetry = false
            }
        }
    }

    private func loadSettingsIfNeeded() async {
        if !settings.isLoaded { await loadSettings() }
    }

    /// Also on return, in case the phone was locked at launch.
    func loadSettings() async {
        await settings.load()
        // Leaves Home only if nothing else picked a tab while the file was read
        let start = AppTab(settings.value.startTab)
        if tab == .home, start != .home { tab = start }
    }

    /// Once, on the first launch after an update, if an earlier check cached that release's notes, never on a fresh install
    private func showWhatsNew(quiet: Bool) async {
        guard let version = AppRelease.version else { return }
        let last = UserDefaults.standard.string(forKey: Self.lastVersionKey)
        guard last != version else { return }
        if last != nil, let notes = await AppRelease.notes(), notes.version == version {
            // Left for the next launch when nobody's looking, or something else has the screen
            guard quiet, sheet == nil, pendingActions == 0, UIApplication.shared.applicationState != .background else { return }
            sheet = .whatsNew(version: version, notes: notes.text)
        }
        UserDefaults.standard.set(version, forKey: Self.lastVersionKey)
    }

    /// Runs only while signed in, so it rests signed out, and each account change rearms it
    private func renewSignInWhenDue(after delay: Duration = .zero) {
        renewal?.cancel()
        renewal = nil
        guard isSignedIn else { return }
        renewal = Task { [api] in
            try? await Task.sleep(for: delay)
            while !Task.isCancelled {
                // Across launches too, as RotateCookies answers 429 to renewals close together.
                let due = await api.auth.renewalDue(every: Self.renewSignInEvery)
                if due > .zero {
                    try? await Task.sleep(for: due, tolerance: .seconds(120))
                } else {
                    await api.renewSignIn()
                }
            }
        }
    }

    /// The account's name and picture, and Library, as the last run saw them, while fresh ones load.
    private func showLastRun() async {
        let generation = accountGeneration
        await settings.load()
        if generation == accountGeneration, account == nil { account = settings.value.account }
        await seedLibrary()
    }

    /// Not a task group, which would wait out `load` all the same.
    private nonisolated static func settled(_ load: Task<Page, any Error>?, within limit: Duration) async {
        guard let load else { return }
        await waitWithTimeout(limit) { _ = try? await load.value }
    }

    /// Runs `work` up to `limit`, cancelling the timer once it finishes and the wait if the limit hits first
    nonisolated static func waitWithTimeout(_ limit: Duration, _ work: @escaping @Sendable () async -> Void) async {
        let (done, finish) = AsyncStream.makeStream(of: Void.self)
        let runner = Task {
            await work()
            finish.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            finish.finish()
        }
        for await _ in done {}
        runner.cancel()
        timer.cancel()
    }

    /// Assigned only on change, so views reading them redraw only then
    func followMirroredSettings() async {
        let changes = Observations { [settings] in
            let s = settings.value
            return MirroredSettings(
                pinned: s.pins(for: self.account),
                folders: s.folders(for: self.account),
                blocked: s.blockedArtists,
                blockedSongs: s.blockedSongs,
                blockAI: s.blockAI,
                sparedArtists: s.sparedArtists,
                hidesExplicit: s.explicitFilter == .hide,
                hiddenTiles: s.hiddenFromSpeedDial,
                albumsByArtist: s.albumsByArtist,
                playerButtons: s.playerButtons,
                swipeLeft: s.swipeLeft,
                swipeRight: s.swipeRight,
                librarySorts: s.librarySorts,
                libraryReversed: s.libraryReversed,
                settingsRead: settings.isLoaded,
                oldestFirstShows: s.oldestFirstShows,
                libraryLayout: s.libraryLayout,
                hidesListened: s.hidesListened,
                hidesPodcasts: s.hidesPodcasts,
                listSorts: s.listSorts,
                newReleases: s.newReleases,
                contentLanguage: s.contentLanguage,
                contentRegion: s.contentRegion,
                discordPreferences: DiscordPreferences(settings: s),
                keepScreenOn: s.keepScreenOn,
                showsTimeRemaining: s.showsTimeRemaining,
                muted: s.muted,
                lyricsRomanisation: s.lyricsRomanisation,
                lyricsTranslation: s.lyricsTranslation,
                lyricPeek: s.lyricPeek,
                youtubeHistory: s.youtubeHistory,
                showsHomeChips: s.showsHomeChips,
                shuffle: s.shuffle,
                repeatMode: s.repeatMode,
                ratingButtons: s.ratingButtons,
                automix: s.automix,
                foldToScrub: s.foldToScrub,
                usesArtworkAccent: s.accent == .artwork
            )
        }
        // The saved sorts arriving at launch change no order
        var sortsRead = false
        var last: MirroredSettings?
        for await next in changes {
            guard next != last else { continue }
            last = next
            if next.settingsRead { contentLocaleChanged(language: next.contentLanguage, region: next.contentRegion) }
            let wasRead = sortsRead
            if next.librarySorts != librarySorts {
                if wasRead { reorder(from: librarySorts, to: next.librarySorts) }
                librarySorts = next.librarySorts
            }
            if next.libraryReversed != libraryReversed { libraryReversed = next.libraryReversed }
            sortsRead = next.settingsRead
            if next.oldestFirstShows != oldestFirstShows { oldestFirstShows = next.oldestFirstShows }
            if next.listSorts != listSorts {
                listSorts = next.listSorts
                listSortByID = Dictionary(next.listSorts.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            }
            if next.libraryLayout != libraryLayout { libraryLayout = next.libraryLayout }
            if next.hidesListened != hidesListened { hidesListened = next.hidesListened }
            if next.hidesPodcasts != hidesPodcasts {
                // Turning podcasts back on drops a Library cached without them
                if wasRead, hidesPodcasts, !next.hidesPodcasts {
                    forget(.library)
                }
                hidesPodcasts = next.hidesPodcasts
            }
            if next.pinned != pinned {
                pinned = next.pinned
                pinnedKeys = Set(next.pinned.lazy.map { PinKey(kind: $0.kind, id: $0.id) })
            }
            if next.folders != folders {
                folders = next.folders
                let filed = Set(next.folders.lazy.flatMap(\.playlists).map(\.id))
                if filed != self.filed { self.filed = filed }
            }
            if next.blocked != blocked {
                blocked = next.blocked
                blockedIndex = ArtistIndex(next.blocked)
            }
            if next.blockedSongs != blockedSongs {
                blockedSongs = next.blockedSongs
                blockedSongIDs = Set(next.blockedSongs.lazy.map(\.id))
            }
            if next.blockAI != blockAI { blockAI = next.blockAI }
            if next.sparedArtists != sparedArtists {
                sparedArtists = next.sparedArtists
                sparedIndex = ArtistIndex(next.sparedArtists)
            }
            if next.hidesExplicit != hidesExplicit { hidesExplicit = next.hidesExplicit }
            if next.hiddenTiles != hiddenTiles {
                hiddenTiles = next.hiddenTiles
                hiddenFromSpeedDial = Set(next.hiddenTiles.lazy.map(\.id))
            }
            if next.albumsByArtist != albumsByArtist { albumsByArtist = next.albumsByArtist }
            if next.playerButtons != playerButtons { playerButtons = next.playerButtons }
            let swipes = (left: next.swipeLeft, right: next.swipeRight)
            if swipes != self.swipes { self.swipes = swipes }
            if next.newReleases != newReleases { newReleases = next.newReleases }
            if next.discordPreferences != discordPreferences { discordPreferences = next.discordPreferences }
            if next.keepScreenOn != keepScreenOn { keepScreenOn = next.keepScreenOn }
            if next.showsTimeRemaining != showsTimeRemaining { showsTimeRemaining = next.showsTimeRemaining }
            if next.muted != muted { muted = next.muted }
            if next.lyricsRomanisation != lyricsRomanisation { lyricsRomanisation = next.lyricsRomanisation }
            if next.lyricsTranslation != lyricsTranslation { lyricsTranslation = next.lyricsTranslation }
            if next.lyricPeek != lyricPeek { lyricPeek = next.lyricPeek }
            if next.youtubeHistory != youtubeHistory { youtubeHistory = next.youtubeHistory }
            if next.showsHomeChips != showsHomeChips { showsHomeChips = next.showsHomeChips }
            if next.shuffle != shuffle { shuffle = next.shuffle }
            if next.repeatMode != repeatMode { repeatMode = next.repeatMode }
            if next.ratingButtons != ratingButtons { ratingButtons = next.ratingButtons }
            if next.automix != automix { automix = next.automix }
            if next.foldToScrub != foldToScrub { foldToScrub = next.foldToScrub }
            if next.usesArtworkAccent != usesArtworkAccent { usesArtworkAccent = next.usesArtworkAccent }
        }
    }

    /// What new releases keep to, nil for everyone's
    var yourReleases: YourReleases? {
        isSignedIn && newReleases == .yourArtists ? YourReleases(radar: releaseRadar?.cards ?? [], artists: libraryArtists) : nil
    }

    /// One refresh shared by Release Radar and Explore, so the day's reads are spent once, the saved radar read
    /// first for each account, left to finish as the day's reads are few
    func refreshReleaseRadar(manual: Bool = false) async {
        guard accountGeneration > 0 else { return }
        let refresh = radarRefresh ?? Task { [generation = accountGeneration] in
            defer { if generation == accountGeneration { radarRefresh = nil } }
            if radarFor != generation {
                let saved = await api.savedReleaseRadar()
                guard generation == accountGeneration else { return }
                (releaseRadar, radarFor) = (saved, generation)
            }
            guard let radar = releaseRadar else { return }
            // Skip automatic Replay decode and artist reads when constrained, saving power or refreshed recently
            let recentlyRefreshed = radarRefreshedAt.map {
                $0.artistsAsked == artistsAsked && $0.at.duration(to: .now) < Self.radarCooldown
            } ?? false
            guard radar.readsLeft(at: .now) > 0,
                  manual || (!recentlyRefreshed && !player.downloads.constrained && !player.savingPower)
            else {
                if !radarRead { radarRead = true }
                return
            }
            let library = isSignedIn ? keptPage(.library)?.page : nil
            // Replay's most played after, so listening imported from elsewhere counts too
            let recent = history.history.heard
            await player.replay.load()
            let heard = await offMain { [stats = player.replay.stats, top = Self.radarReplaySongs, recent] in
                let played = stats.mostPlayed(top: top)
                let ids = Set(recent.map(\.id))
                return recent + played.filter { !ids.contains($0.id) }
            }
            // Shown as each read finds some, as a first fill takes a while
            let fresh = await api.refreshReleaseRadar(radar, library: library, sorts: librarySorts, heard: heard, at: .now) { found in
                await MainActor.run { if generation == self.accountGeneration, self.releaseRadar != found { self.releaseRadar = found } }
            }
            guard generation == accountGeneration else { return }
            if fresh.radar != radar { api.saveReleaseRadar(fresh.radar) }
            if releaseRadar != fresh.radar { releaseRadar = fresh.radar }
            if radarOffline != fresh.offline { radarOffline = fresh.offline }
            if !fresh.offline { radarRefreshedAt = (.now, artistsAsked) }
            if !radarRead { radarRead = true }
        }
        radarRefresh = refresh
        await refresh.value
    }

    private static let radarReplaySongs = 300
    private static let radarCooldown: Duration = .seconds(3_600)

    /// One read shared by the pages asking, serving a fresh disk copy before hitting the network
    func readLibraryArtists() async {
        guard isSignedIn, newReleases == .yourArtists, artistsReadFor != artistsAsked else { return }
        let last = songsReadFor == songsAsked ? libraryArtists : nil
        let canUseDisk = libraryArtists == nil && artistsAsked == 0 && songsAsked == 0
        let read = artistsRead ?? Task { [api, generation = accountGeneration, asked = artistsAsked, songs = songsAsked] in
            if canUseDisk, let saved = await Self.savedLibraryArtists() {
                guard generation == accountGeneration, !Task.isCancelled else { return }
                (libraryArtists, artistsReadFor, songsReadFor) = (saved, asked, songs)
                artistsRead = nil
                return
            }
            let artists = try? await api.libraryArtists(keeping: last)
            guard generation == accountGeneration, !Task.isCancelled else { return }
            if let artists {
                (libraryArtists, artistsReadFor, songsReadFor) = (artists, asked, songs)
                FileStore.shared.save(artists, to: .libraryArtists)
            }
            artistsRead = nil
        }
        artistsRead = read
        await read.value
    }

    /// The artists saved within a day, aged by the file's date, read off the main actor
    @concurrent
    private nonisolated static func savedLibraryArtists() async -> LibraryArtists? {
        guard let saved = FileStore.shared.modifiedAt(.libraryArtists), (0..<86_400).contains(Date.now.timeIntervalSince(saved)) else { return nil }
        return FileStore.shared.load(LibraryArtists.self, from: .libraryArtists)
    }

    /// Read again where shown, the last set kept meanwhile, as a follow or a saved album may change who they are
    func libraryArtistsChanged(songs: Bool) {
        artistsRead.take()?.cancel()
        artistsAsked += 1
        if songs { songsAsked += 1 }
        FileStore.shared.remove(.libraryArtists)
    }

    /// Replaces `theme` only when its inputs change, so unrelated setting edits construct nothing
    func followTheme() async {
        let changes = Observations { [settings] in
            ThemeKey(look: settings.value.look, accent: settings.value.accent, artwork: self.artwork?.vivid, system: self.appearance)
        }
        var lastKey: ThemeKey?
        for await key in changes where key != lastKey {
            lastKey = key
            let next = Theme(look: key.look, accent: key.accent, artworkAccent: key.artwork, system: key.system)
            if next != theme { theme = next }
        }
    }

    /// Sampled from memory first, fetching over the wire only when Now Playing or the artwork accent needs it
    func followArtwork(of url: String?, fetch: Bool = true) async {
        guard url != artworkURL, !Task.isCancelled else { return }
        // Without artwork, the last song's colour would linger.
        guard let url else {
            clearArtwork()
            return
        }
        let image: CGImage?
        if let cached = ImagePipeline.shared.cachedImage(for: url, atLeast: ImagePipeline.smallEdge, orSmaller: true) {
            image = cached
        } else if fetch {
            image = await LyricCard.artwork(url)
        } else {
            clearArtwork()
            return
        }
        guard !Task.isCancelled else { return }
        guard let image else {
            if player.current?.thumbnail == url { clearArtwork() }
            return
        }
        let colours = await ArtworkColours.of(image)
        guard !Task.isCancelled, player.current?.thumbnail == url else { return }
        artworkURL = url
        if artwork != colours { artwork = colours }
    }

    private func clearArtwork() {
        artworkURL = nil
        if artwork != nil { artwork = nil }
    }

    private static let accountCheckedAtKey = "Lily.accountCheckedAt"
    private static let lastVersionKey = "Lily.lastVersion"
    private static let accountRefreshEvery: TimeInterval = 24 * 60 * 60

    /// A signed-out menu leaves the sign-in to `checkSignIn`, which its answer sets off.
    func refreshAccount(force: Bool = false) async {
        guard isSignedIn else {
            if account != nil { account = nil }
            return
        }
        await settings.load()
        // Taken first, so a switch meanwhile doesn't file this answer under the new login
        let session = await api.auth.activeID
        if !force, let saved = settings.value.account,
           let checked = UserDefaults.standard.object(forKey: Self.accountCheckedAtKey) as? Date {
            let age = Date.now.timeIntervalSince(checked)
            if age >= 0, age < Self.accountRefreshEvery {
                if account == nil { account = saved }
                await api.auth.remember(saved, for: session)
                return
            }
        }
        let generation = accountGeneration
        let found: Account?
        do {
            found = try await api.account()
        } catch {
            // YouTube couldn't be asked, which says nothing of the sign-in.
            return
        }
        // Before the check, which then also covers this wait, the login's ID keeps it off another
        if let found { await api.auth.remember(found, for: session) }
        guard generation == accountGeneration else { return }
        // Kept for the next start, with the pins as this account's, written only as they change.
        if let found {
            var kept = settings.value
            // A switch clears it first, so one still here is this login's
            if let saved = kept.account { player.downloads.accountRenamed(from: saved, to: found) }
            kept.account = found
            kept.keepPins(for: found)
            if kept != settings.value { settings.value = kept }
            UserDefaults.standard.set(Date.now, forKey: Self.accountCheckedAtKey)
        }
        if account != found { account = found }
    }

    /// Once YouTube answers a signed-in request as signed out: checks the cookie, as a session can end at any time.
    private func checkSignIn() async {
        // An answer to a request sent before the cookie was removed.
        guard isSignedIn else { return }
        let generation = accountGeneration
        var valid = await api.isSessionValid()
        // A stale cookie may only need renewing.
        if valid == false {
            await api.renewSignIn()
            valid = await api.isSessionValid()
        }
        // Signing in or out meanwhile makes the answer another account's.
        guard generation == accountGeneration else { return }
        if valid == false {
            // With another login taking over, the switch shows its own toast
            if await !signOut(quietly: true) { showToast("YouTube signed you out") }
            return
        }
        // A renewed session has its name and picture back.
        if account == nil { await refreshAccount(force: true) }
        // Answers arriving meanwhile wait, so the cookie isn't checked at each.
        try? await Task.sleep(for: Self.signInRecheckAfter)
    }

    private func dropPages() {
        pageCache.removeAll()
        historyCache = nil
        pageLoads.values.forEach { $0.cancel() }
        pageLoads.removeAll()
        pageRefreshes.values.forEach { $0.cancel() }
        pageRefreshes.removeAll()
        homeArtPrefetch.take()?.cancel()
        // Another account's or language's
        if !homeChips.isEmpty { homeChips = [] }
        if homeMood != nil { homeMood = nil }
        pageGeneration += 1
    }

    private func contentLocaleChanged(language: String?, region: String?) {
        let changed = api.setContentLocale(language: language, region: region)
        guard dropSavedPagesOfOtherLocale(language: language, region: region) else { return }
        dropPages()
        // Neither reported is a change since the last launch, which may be the language
        if changed.language || !changed.region { libraryArtistsChanged(songs: true) }
    }

    /// Drops everything the last account loaded. `quietly`, as for a rejected sign-in, skips the toast and tab switch.
    func accountChanged(quietly: Bool = false) async {
        // First, so the last account's pins are gone before anything waits.
        if account != nil { account = nil }
        UserDefaults.standard.removeObject(forKey: Self.accountCheckedAtKey)
        cancelUpload()
        await api.forgetVisitorData()
        let signedIn = await api.auth.isSignedIn
        if isSignedIn != signedIn { isSignedIn = signedIn }
        renewSignInWhenDue()
        // It may be another account's.
        if settings.value.account != nil { settings.value.account = nil }
        api.forgetSavedPages()
        Spotlight.show([], in: .playlists)
        dropPages()
        libraryArtistsChanged(songs: true)
        if libraryArtists != nil { libraryArtists = nil }
        radarRefresh.take()?.cancel()
        radarRefreshedAt = nil
        if releaseRadar != nil { releaseRadar = nil }
        if radarRead { radarRead = false }
        if radarOffline { radarOffline = false }
        // A held delete the old account never sends would keep its guard forever
        if !libraryEdits.isEmpty { libraryEdits.removeAll() }
        accountGeneration += 1
        if !quietly {
            if sheet != nil { sheet = nil }
            showToast(isSignedIn ? "Signed in" : "Signed out")
            let target: AppTab = isSignedIn ? .library : .home
            if tab != target { tab = target }
            let stack = navigation(for: tab)
            if !stack.routes.isEmpty { stack.routes.removeAll() }
        }
        await player.accountDidChange()
        await refreshAccount(force: true)
    }

    /// Another login taking over is a switch, paused and shown as one, so only the last can go quietly
    @discardableResult
    func signOut(quietly: Bool = false) async -> Bool {
        player.leaveJam()
        // Not when quiet, as YouTube has already refused the cookie
        if !quietly { await sendHeldEdits() }
        await api.auth.signOut()
        let handsOver = await api.auth.isSignedIn
        // Uploads play only signed in
        if handsOver || player.current?.isUpload == true { player.setPaused(true) }
        await accountChanged(quietly: quietly && !handsOver)
        return handsOver
    }

    /// Runs an action from outside the screens, a refusal shown as a toast
    func performShowingRefusal(_ action: AppAction) async {
        if let refusal = await perform(action) { showToast(refusal) }
    }

    func showToast(_ message: LocalizedStringResource, undo: (() -> Void)? = nil) {
        toast = Toast(id: (toast?.id ?? 0) + 1, message: String(localized: message), undo: undo)
        toastEdit = nil
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: Self.toastFor)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    /// A sheet's load, a failure toasted and the sheet closed, quiet when closed while loading
    func loadOrDismiss(_ dismiss: DismissAction, failure: (String) -> LocalizedStringResource, _ work: @MainActor () async throws -> Void) async {
        do {
            try await work()
        } catch let error where !Task.isCancelled {
            showToast(failure(sentence(for: error)))
            dismiss()
        } catch {}
    }

    func closeToast(undoing: Bool) {
        guard let shown = toast, let undo = shown.undo else { return }
        if undoing { undo() }
        // Unless the undo toasted why it couldn't
        if toast == shown { toast = nil }
    }

    var isTransferring: Bool { player.downloads.isActive || uploading != nil }

    /// iOS gives downloads and uploads only a short while in the background, while music plays they carry on anyway
    func keepTransferring(_ active: Bool) {
        if active, transferTime == .invalid {
            transferTime = UIApplication.shared.beginBackgroundTask(withName: "Transfers") { [weak self] in
                self?.player.persistSession()
                self?.keepTransferring(false)
            }
        } else if !active, transferTime != .invalid {
            UIApplication.shared.endBackgroundTask(transferTime)
            transferTime = .invalid
        }
    }

    /// Flushes any debounced Keychain cookie rotations under a short background assertion so iOS doesn't suspend mid-write
    func flushAuthInBackground() {
        endAuthFlushTime()
        authFlushTime = UIApplication.shared.beginBackgroundTask(withName: "AuthFlush") { [weak self] in
            self?.endAuthFlushTime()
        }
        let started = authFlushTime
        Task { [weak self, api] in
            await api.auth.flush()
            self?.endAuthFlushTime(matching: started)
        }
    }

    private func endAuthFlushTime(matching expected: UIBackgroundTaskIdentifier? = nil) {
        let current = authFlushTime
        guard current != .invalid, expected == nil || current == expected else { return }
        UIApplication.shared.endBackgroundTask(current)
        authFlushTime = .invalid
    }

    /// Shrinks the artwork cache in the background, keeping the playing song's: after `trimArtworkAfter` while music
    /// plays, so a quick look elsewhere keeps Back's art, else at once, as a suspended app runs no timer.
    func hideArtwork(_ hidden: Bool) {
        artworkTrim?.cancel()
        artworkTrim = nil
        if !hidden {
            ImagePipeline.shared.setHidden(false)
            if widgetNeedsRefresh {
                widgetNeedsRefresh = false
                Task { await refreshWidgetConfiguration() }
            }
            return
        }
        widgetNeedsRefresh = true
        homeArtPrefetch.take()?.cancel()
        if !player.isPlaying {
            ImagePipeline.shared.setHidden(true, keeping: player.current?.thumbnail)
            // Free the warmed JS solver when backgrounded while paused
            YTMusic.evictSolver()
        } else {
            artworkTrim = Task { [weak self] in
                try? await Task.sleep(for: Self.trimArtworkAfter)
                guard let self, !Task.isCancelled else { return }
                ImagePipeline.shared.setHidden(true, keeping: player.current?.thumbnail)
            }
        }
    }

    /// Each tab's own stack of pages, observed apart so a push redraws one.
    func navigation(for tab: AppTab) -> TabNavigation {
        switch tab {
        case .home: home
        case .explore: explore
        case .library: library
        case .history: played
        case .search: search
        }
    }

    /// Home tapped again at its root leaves a mood for Home's own feed, as Windows' Home button does
    func reselectedHome() {
        if home.routes.isEmpty, homeMood != nil { homeMood = nil }
    }

    /// Pushes `route` on the tab in view, closing whatever is presented.
    func open(_ route: Route) {
        if sheet != nil { sheet = nil }
        let stack = navigation(for: tab)
        // Already on top: pushing again would only stack a copy.
        guard stack.routes.last != route else { return }
        stack.routes.append(route)
    }
}

/// Identifies a pinned card in O(1), matching `Card.matches`
nonisolated struct PinKey: Hashable, Sendable {
    let kind: CardKind
    let id: String
}

/// O(1) artist lookup by ID or ASCII lowercased name, falling back to `ArtistRef.matches` only for non-ASCII entries
nonisolated struct ArtistIndex: Equatable, Sendable {
    private var ids: Set<String> = []
    private var asciiNames: Set<String> = []
    private var nonASCII: [ArtistRef] = []

    init(_ artists: [ArtistRef] = []) {
        for artist in artists {
            if let id = artist.id { ids.insert(id) }
            if artist.name.utf8.allSatisfy({ $0 < 128 }) {
                asciiNames.insert(artist.name.lowercased())
            } else {
                nonASCII.append(artist)
            }
        }
    }

    func contains(_ artist: ArtistRef) -> Bool {
        if ids.isEmpty, asciiNames.isEmpty, nonASCII.isEmpty { return false }
        if let id = artist.id, ids.contains(id) { return true }
        if !asciiNames.isEmpty {
            let lower = artist.name.utf8.allSatisfy { $0 < 128 && ($0 < 65 || $0 > 90) } ? artist.name : artist.name.lowercased()
            if asciiNames.contains(lower) { return true }
        }
        return !nonASCII.isEmpty && nonASCII.contains(where: artist.matches)
    }
}

private nonisolated struct ThemeKey: Equatable, Sendable {
    let look: Look
    let accent: Accent
    let artwork: RGB?
    let system: ColorScheme
}

private nonisolated struct MirroredSettings: Equatable, Sendable {
    let pinned: [Card]
    let folders: [PlaylistFolder]
    let blocked: [ArtistRef]
    let blockedSongs: [Card]
    let blockAI: Bool
    let sparedArtists: [ArtistRef]
    let hidesExplicit: Bool
    let hiddenTiles: [Card]
    let albumsByArtist: Bool
    let playerButtons: Set<PlayerAction>
    let swipeLeft: SwipeAction
    let swipeRight: SwipeAction
    let librarySorts: [LibraryList: LibrarySort]
    let libraryReversed: Set<LibraryList>
    let settingsRead: Bool
    let oldestFirstShows: Set<String>
    let libraryLayout: LibraryLayout
    let hidesListened: Bool
    let hidesPodcasts: Bool
    let listSorts: [ListSort]
    let newReleases: NewReleases
    let contentLanguage: String?
    let contentRegion: String?
    let discordPreferences: DiscordPreferences
    let keepScreenOn: KeepAwake
    let showsTimeRemaining: Bool
    let muted: Bool
    let lyricsRomanisation: Bool
    let lyricsTranslation: LyricsTranslation
    let lyricPeek: Bool
    let youtubeHistory: Bool
    let showsHomeChips: Bool
    let shuffle: ShuffleMode
    let repeatMode: RepeatMode
    let ratingButtons: Bool
    let automix: Bool
    let foldToScrub: Bool
    let usesArtworkAccent: Bool
}
