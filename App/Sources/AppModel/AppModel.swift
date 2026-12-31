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
    /// One for every opening of its screen, so a new one waits for the last to give the microphone back
    @ObservationIgnored private(set) lazy var recogniser = SongRecogniser(player: player, api: api)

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
    /// A sheet opened from Now Playing or song recognition, shown over it so its open panel stays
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
    var isRestored = false
    /// Quick actions, links and intents waiting on the restore, so the launch knows one is on its way
    @ObservationIgnored var pendingActions = 0

    /// A stored sign-in cookie counts, so pages load without waiting for YouTube to confirm it.
    var isSignedIn = false
    var account: Account?
    /// The login they were fetched for, so Settings never offers another login's channels
    var channels: (login: UUID, list: [AccountChannel])?
    @ObservationIgnored var channelsLoad: Task<Void, Never>?
    /// Bumped whenever the account changes, so the last account's results are dropped. Zero until the stored sign-in
    /// is read, before which only Home's launch request loads, taken over by Home's first load in its generation.
    var accountGeneration = 0
    var pageGeneration = 0
    /// Signed-in Home's mood chips, kept from its feed so they stay over a mood's
    var homeChips: [HomeChip] = []
    /// The mood chip Home shows the feed of, by its params, nil for Home's own
    var homeMood: String?

    var theme: Theme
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
    private(set) var hidesExplicit = false
    /// Whether artist pages lead with albums, kept apart likewise
    private(set) var albumsByArtist = false
    private(set) var librarySorts: [LibraryList: LibrarySort] = [:]
    private(set) var libraryReversed: Set<LibraryList> = []
    /// Playlists' and albums' song orders, kept apart likewise
    private(set) var listSorts: [ListSort] = []
    /// Keyed by playlist or album ID, so `listSort(on:)` is O(1)
    private(set) var listSortByID: [String: ListSort] = [:]
    private(set) var libraryLayout = LibraryLayout.grid
    private(set) var oldestFirstShows: Set<String> = []
    /// Shows' pages leave out episodes listened to, kept apart likewise
    private(set) var hidesListened = false
    /// Shows and episodes leave Home, Library and search, kept apart likewise
    private(set) var hidesPodcasts = false
    /// Whose new releases Explore shows, kept apart likewise
    private(set) var newReleases = NewReleases.everyone
    /// The account's Library artists, read once a session while new releases keep to them, and again after an edit
    var libraryArtists: LibraryArtists?
    /// Bumped by an edit that may change them, so a page showing them reads them again
    var artistsAsked = 0
    /// This account's Release Radar, read from disk then refreshed where shown
    var releaseRadar: ReleaseRadar?
    /// A refresh has finished for this account, and whether the last found YouTube unreachable
    var radarRead = false
    var radarOffline = false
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
    var artwork: ArtworkColours?
    @ObservationIgnored var artworkURL: String?
    var toast: Toast?
    /// GitHub has a newer release, looked for once a launch.
    var hasUpdate = false
    /// Signed-in Discord account and gateway state, observed only by Settings
    var discordUser: DiscordUser?
    var discordState = DiscordConnectionState.signedOut
    var discordConnecting = false
    var discordSigningOut = false
    /// Kept apart from Settings so unrelated edits don't wake Discord observation
    private(set) var discordPreferences = DiscordPreferences(settings: Settings())

    @ObservationIgnored let home = TabNavigation()
    @ObservationIgnored let explore = TabNavigation()
    @ObservationIgnored let library = TabNavigation()
    @ObservationIgnored let played = TabNavigation()
    @ObservationIgnored let search = TabNavigation()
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
    @ObservationIgnored var homeDeferred = false
    /// First-screen Home artwork prefetch, cancelled on background or page drop
    @ObservationIgnored var homeArtPrefetch: Task<Void, Never>?
    @ObservationIgnored var toastTask: Task<Void, Never>?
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
    @ObservationIgnored var authFlushTime = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored var artworkTrim: Task<Void, Never>?
    @ObservationIgnored var renewal: Task<Void, Never>?
    @ObservationIgnored var needsLockedStoreRetry = true
    @ObservationIgnored var lockedStoreReload: Task<Void, Never>?
    @ObservationIgnored var artistsRead: Task<Void, Never>?
    @ObservationIgnored var artistsReadFor = -1
    /// Bumped when a rating or saved album may change the songs' artists, a follow never does
    @ObservationIgnored var songsAsked = 0
    @ObservationIgnored var songsReadFor = -1
    @ObservationIgnored var radarRefresh: Task<Void, Never>?
    @ObservationIgnored var radarFor = -1
    @ObservationIgnored var radarRefreshedAt: (at: ContinuousClock.Instant, artistsAsked: Int)?
    /// The widget's last song and its writes so far
    @ObservationIgnored var widgetShown: NowPlayingSnapshot?
    /// The playlists Siri last knew by name
    @ObservationIgnored var siriPlaylists: [PlaylistEntity] = []
    @ObservationIgnored var widgetWrites = 0
    @ObservationIgnored var widgetArtworkAllowed = false
    @ObservationIgnored var widgetNeedsRefresh = false
    @ObservationIgnored var widgetDebounce: Task<Void, Never>?
    /// For the widget and Discord, looser as they read once up to a quarter second after a seek
    let seekHold = SeekHold(tolerance: 0.5)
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
        theme = Theme(look: settings.value.look, accent: settings.value.accent, artworkAccent: nil, system: .dark)
        // Here, for the app's life: a view's task would end with a scene teardown, and the one-consumer stream with it.
        Task { [toasts = player.toasts] in
            for await message in toasts { showToast("\(message)") }
        }
        Task { [skips = player.segmentSkips] in
            for await skipped in skips {
                showToast(skipped.category.skippedMessage, undo: skipped.undoable ? { [player] in player.undoSkip(skipped) } : nil)
            }
        }
    }

    func setHasCurrent(_ active: Bool) {
        if hasCurrent != active { hasCurrent = active }
    }

    /// Assigned only on change, so views reading them redraw only then
    func followMirroredSettings() async {
        let changes = Observations { [settings] in (settings.value, self.account, settings.isLoaded) }
        // The saved sorts arriving at launch change no order
        var sortsRead = false
        for await (next, account, isLoaded) in changes {
            if isLoaded { contentLocaleChanged(language: next.contentLanguage, region: next.contentRegion) }
            let wasRead = sortsRead
            if next.librarySorts != librarySorts {
                if wasRead { reorder(from: librarySorts, to: next.librarySorts) }
                librarySorts = next.librarySorts
            }
            if next.libraryReversed != libraryReversed { libraryReversed = next.libraryReversed }
            sortsRead = isLoaded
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
            let pinned = next.pins(for: account)
            if pinned != self.pinned {
                self.pinned = pinned
                pinnedKeys = Set(pinned.lazy.map { PinKey(kind: $0.kind, id: $0.id) })
            }
            let folders = next.folders(for: account)
            if folders != self.folders {
                self.folders = folders
                let filed = Set(folders.lazy.flatMap(\.playlists).map(\.id))
                if filed != self.filed { self.filed = filed }
            }
            if next.blockedArtists != blocked {
                blocked = next.blockedArtists
                blockedIndex = ArtistIndex(next.blockedArtists)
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
            let hidesExplicit = next.explicitFilter == .hide
            if hidesExplicit != self.hidesExplicit { self.hidesExplicit = hidesExplicit }
            if next.hiddenFromSpeedDial != hiddenTiles {
                hiddenTiles = next.hiddenFromSpeedDial
                hiddenFromSpeedDial = Set(next.hiddenFromSpeedDial.lazy.map(\.id))
            }
            if next.albumsByArtist != albumsByArtist { albumsByArtist = next.albumsByArtist }
            if next.playerButtons != playerButtons { playerButtons = next.playerButtons }
            let swipes = (left: next.swipeLeft, right: next.swipeRight)
            if swipes != self.swipes { self.swipes = swipes }
            if next.newReleases != newReleases { newReleases = next.newReleases }
            let discordPreferences = DiscordPreferences(settings: next)
            if discordPreferences != self.discordPreferences { self.discordPreferences = discordPreferences }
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
            let usesArtworkAccent = next.accent == .artwork
            if usesArtworkAccent != self.usesArtworkAccent { self.usesArtworkAccent = usesArtworkAccent }
        }
    }

    var isTransferring: Bool { player.downloads.isActive || uploading != nil }

    /// iOS gives downloads and uploads only a short while in the background, while music plays they carry on anyway
    func keepTransferring(_ active: Bool) {
        if active, transferTime == .invalid {
            transferTime = UIApplication.shared.beginBackgroundTask(withName: "Transfers") { [weak self] in
                self?.player.persistSession()
                self?.keepTransferring(false)
            }
        } else if !active {
            transferTime.end()
        }
    }
}

extension UIBackgroundTaskIdentifier {
    /// Safe to call twice, and with `expected` a late finish never ends a newer task
    mutating func end(matching expected: Self? = nil) {
        let current = self
        guard current != .invalid, expected == nil || current == expected else { return }
        self = .invalid
        UIApplication.shared.endBackgroundTask(current)
    }
}

/// Identifies a pinned card in O(1), matching `Card.matches`
nonisolated struct PinKey: Hashable, Sendable {
    let kind: CardKind
    let id: String
}
