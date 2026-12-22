import Foundation

public struct Settings: Codable, Equatable, Sendable {
    /// YTMCore cannot see YTMAudio's EqualiserBands, so its bands are repeated here and checked by a test.
    static let equaliserFrequencies: [Float] = [31, 62, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    /// In the order Settings offers them.
    public static let speeds = [0.8, 0.9, 1.0, 1.1, 1.2, 1.3]
    /// The crossfade lengths Settings offers, in seconds.
    public static let crossfadeLengths: [Double] = [1, 2, 3, 4, 5, 6, 8, 10, 12]
    /// The audio cache caps Settings offers, in bytes.
    public static let audioCacheSizes: [Int64] = [20, 40, 100, 250, 500, 1_000, 2_000].map { $0 * 1_000_000 }
    /// Radio song length caps in minutes, 0 for none
    public static let radioLengths = [0, 5, 8, 10, 15]
    /// `playCountsAfter` choices in seconds
    public static let playCountDelays = [10, 30, 60]
    /// `scrobblePercent` choices
    public static let scrobblePercents = [25, 50, 75, 90]
    /// The player's row fits no more
    public static let maxPlayerButtons = 5
    /// So the menu offering them stays short
    public static let maxEqualiserPresets = 20

    public var muted = false
    /// On networks that aren't metered
    public var quality: AudioQuality = .high
    /// On metered networks such as cellular and hotspots
    public var meteredQuality: AudioQuality = .high
    /// Monochrome's FLAC in place of YouTube's stream where it has the song, off metered networks
    public var lossless = false
    public var normalise: Normalise = .normal
    /// Fade each track into the next, rather than playing them gaplessly.
    public var crossfade = false
    /// Long enough to blend two songs, short enough to keep most of an ending.
    public var crossfadeSeconds = 6.0
    public var crossfadeCurve: CrossfadeCurve = .equalPower
    /// Blends tracks by their sound, in place of the crossfade.
    public var automix = false
    /// Skips blend briefly rather than cut
    public var fadeOnSkip = false
    /// Cuts silence before each song's first sound and after its last
    public var skipSilence = false
    /// SponsorBlock's parts skipped in music videos and episodes
    public var skipSegments: Set<SegmentCategory> = [.musicOfftopic]
    /// Pauses as the device playing is unplugged, rather than carrying on through the next.
    public var pauseOnUnplug = true
    /// Pauses at zero system volume, staying paused until Play
    public var pauseAtZeroVolume = false
    /// Opening Lily plays the last song from where it stopped
    public var resumeOnOpen = false
    /// Songs played lately kept on the phone, past which the least recently played go.
    public var audioCacheBytes: Int64 = 500_000_000
    /// One of `speeds`, keeping the pitch
    public var speed = 1.0
    public var autoplay = true
    /// Play next and Add to queue skip or move songs already waiting, rather than adding them twice
    public var avoidQueueDuplicates = false
    /// Tapping a song plays it after the current one, rather than replacing the queue
    public var tapKeepsQueue = false
    /// Radios and autoplay leave out longer songs, 0 for no limit
    public var radioMaxMinutes = 0
    /// Radios and autoplay leave out videos
    public var radioSongsOnly = false
    public var shuffle: ShuffleMode = .off
    public var repeatMode: RepeatMode = .off
    public var equaliserEnabled = false
    /// Each band's gain in dB, kept while the equaliser is off.
    public var equaliserGains: [Float] = Array(repeating: 0, count: Settings.equaliserFrequencies.count)
    /// Oldest first, offered after the standard ones
    public var equaliserPresets: [EqualiserPreset] = []
    /// By output device, oldest first
    public var headphoneProfiles: [HeadphoneProfile] = []
    public var crossfeed: Crossfeed = .off
    public var widen = false
    public var mono = false
    /// From -1, the left side alone, to 1, the right.
    public var balance: Float = 0
    public var reverb: Reverb = .off
    /// How much of the reverb's space is heard, 0 to 1, with 0.5 its own level
    public var reverbMix: Float = 0.5
    /// Report songs played to the signed-in account's YouTube history.
    public var youtubeHistory = true
    /// Neither history records plays, scrobbling carries on
    public var historyPaused = false
    /// Seconds, or half a shorter song, before a play reaches Speed dial
    public var playCountsAfter = 30
    /// How much of a song plays before it's scrobbled, capped at four minutes
    public var scrobblePercent = 50
    /// Liking a song loves it on Last.fm, unliking unloves it
    public var lastFMLove = false
    public var ratingButtons = true
    /// The scrubber's right-hand time counts down what is left rather than showing the length
    public var showsTimeRemaining = false
    /// Disliked songs are left out of what plays unless picked by hand
    public var skipDisliked = true
    public var playerButtons: Set<PlayerAction> = [.sleepTimer, .airPlay, .lyrics, .upNext]
    public var look: Look = .black
    public var accent: Accent = .lily
    /// Off metered networks, as downloads, since each clip is several MB.
    public var animatedArt: AnimatedArt = .wifi
    /// Each lyric line's translation, beneath it or in its place
    public var lyricsTranslation: LyricsTranslation = .off
    /// Likewise its romanisation.
    public var lyricsRomanisation = false
    /// Every song's lyrics moved later, earlier below zero, in tenths, on top of each song's own timing
    public var lyricsOffsetTenths = 0
    /// Censored words filled in from another lyrics site that has the same lines
    public var fillCensoredLyrics = true
    /// The line being sung, under the title on Now Playing
    public var lyricPeek = true
    /// The account has been served Premium formats, so songs without them (music videos) never mark it as not Premium.
    public var premiumAccount = false
    /// The account was taken as without Premium: songs start on the free stream while a background check confirms it.
    public var noPremium = false
    public var downloadQuality: AudioQuality = .high
    /// Downloads wait for a network that isn't metered, as cellular and hotspots are.
    public var downloadOnWiFiOnly = true
    /// Keeps a pick of the songs this phone plays downloaded, picked afresh each day.
    public var smartDownloads = false
    public var smartDownloadCount = 50
    /// On iPhone Duo, folding the half-open hinge skips back and opening it skips ahead.
    public var foldToScrub = false
    public var startTab = StartTab.home
    public var keepScreenOn = KeepAwake.never
    /// The signed-in account as last loaded, its name and picture shown at once on the next start.
    public var account: Account?
    /// Songs, albums, playlists and artists pinned to the top of Library, first pinned first.
    public var pinned: [Card] = []
    /// Library's playlist folders, first made first
    public var folders: [PlaylistFolder] = []
    /// The account the pins and folders were made on; nil for those no account has claimed yet.
    public var pinsAccount: Account?
    /// Every other account's pins and folders, swapped in by `keepPins` as it signs in again
    var parkedPins: [ParkedPins] = []
    /// Artists whose songs play only when chosen, oldest first; unlike pins, every account's on this phone.
    public var blockedArtists: [ArtistRef] = []
    /// Artists the AI list names wrongly, played all the same unless blocked by hand
    public var sparedArtists: [ArtistRef] = []
    /// Songs that play only when chosen, oldest first, as untracked cards so the file stays small
    public var blockedSongs: [Card] = []
    /// Tiles taken off Home's Speed dial, as untracked cards so Settings can list them for restoring
    public var hiddenFromSpeedDial: [Card] = []
    /// Leaves out artists a community list names as making AI music
    public var blockAI = false
    public var explicitFilter = ExplicitFilter.off
    /// Albums before songs on artist pages, named when it ordered Library's albums too
    public var albumsByArtist = false
    /// Each Library list's order, Recently added until chosen
    public var librarySorts: [LibraryList: LibrarySort] = [:]
    /// Which Library lists are flipped upside down
    public var libraryReversed: Set<LibraryList> = []
    /// Playlists' and albums' song orders by ID, latest first, at most `maxListSorts`
    public private(set) var listSorts: [ListSort] = []
    static let maxListSorts = 100
    public var libraryLayout = LibraryLayout.grid
    /// Shows listed oldest first by playlist ID, the rest newest first
    public var oldestFirstShows: Set<String> = []
    /// Shows' pages leave out episodes listened to
    public var hidesListened = false
    /// Shows and episodes leave Home, Library and search, History and Replay keeping plays made
    public var hidesPodcasts = false
    /// Home's mood pills, All, Energise and the rest
    public var showsHomeChips = true
    /// The tab bar and mini player shrink while a page scrolls
    public var collapsesBar = true
    public var newReleases = NewReleases.everyone
    /// Taptic taps as Lily's own controls are used
    public var haptics = true
    /// Nothing until chosen, as the system's back swipe goes that way too
    public var swipeRight: SwipeAction = .none
    public var swipeLeft: SwipeAction = .addToQueue
    public var contentLanguage: String?
    public var contentRegion: String?
    public var discordEnabled = false
    public var discordDisplay: DiscordDisplayStyle = .song
    public var discordShowWhenPaused = false
    public var discordShowButton = true
    public var discordHideEpisodes = false
    public var discordStatus: DiscordStatus = .online
    /// Empty uses Lily as the activity name
    public var discordAppName = ""
    public var jamName = JamMember.unnamed

    public init() {}

    public func quality(metered: Bool) -> AudioQuality {
        metered ? meteredQuality : quality
    }

    /// Blocks `artist`, or unblocks it, answering whether it is now blocked.
    public mutating func toggleBlock(_ artist: ArtistRef) -> Bool {
        let blocking = !blockedArtists.contains(where: artist.matches)
        if blocking { blockedArtists.append(artist) } else { blockedArtists.removeAll(where: artist.matches) }
        return blocking
    }

    /// By video ID alone, answering whether it is now blocked
    public mutating func toggleBlock(song track: Track) -> Bool {
        let blocking = !blockedSongs.contains { $0.id == track.id }
        if blocking {
            blockedSongs.append(Card(kind: .song, id: track.id, title: track.title, subtitle: track.artistNames))
        } else {
            blockedSongs.removeAll { $0.id == track.id }
        }
        return blocking
    }

    public var blockedSongIDs: Set<String> { Set(blockedSongs.lazy.map(\.id)) }

    /// Kept slim like blocked songs, with no art or track, so the file stays small
    public mutating func hideFromSpeedDial(_ card: Card) {
        guard !hiddenFromSpeedDial.contains(where: card.matches) else { return }
        hiddenFromSpeedDial.append(Card(kind: card.kind, id: card.id, title: card.title, subtitle: card.subtitle))
    }

    /// A full player takes no more
    public mutating func togglePlayerButton(_ action: PlayerAction) {
        if playerButtons.remove(action) == nil, playerButtons.count < Self.maxPlayerButtons {
            playerButtons.insert(action)
        }
    }

    /// Replaces a same-named preset in any case, false for an empty name or full list
    public mutating func saveEqualiserPreset(named name: String) -> Bool {
        guard let name = Self.named(name) else { return false }
        let preset = EqualiserPreset(name: name, gains: equaliserGains)
        if let index = equaliserPresets.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            equaliserPresets[index] = preset
        } else if equaliserPresets.count < Self.maxEqualiserPresets {
            equaliserPresets.append(preset)
        } else {
            return false
        }
        return true
    }

    /// Exact match, as the menu shows the name
    public mutating func removeEqualiserPreset(named name: String) {
        equaliserPresets.removeAll { $0.name == name }
    }

    /// The pins, for the account they were made on only.
    public func pins(for account: Account?) -> [Card] {
        owns(account) ? pinned : []
    }

    /// The folders, for the pins' account only
    public func folders(for account: Account?) -> [PlaylistFolder] {
        owns(account) ? folders : []
    }

    private func owns(_ account: Account?) -> Bool {
        guard let account, let owner = pinsAccount else { return false }
        return Self.same(owner, account)
    }

    /// Makes `account`'s pins and folders the ones in use, parking another account's, unclaimed ones go to the first
    /// account seen
    public mutating func keepPins(for account: Account) {
        defer { pinsAccount = account }
        if let owner = pinsAccount {
            guard !Self.same(owner, account) else { return }
            parkedPins.removeAll { Self.same($0.account, owner) }
            if !pinned.isEmpty || !folders.isEmpty { parkedPins.append(ParkedPins(account: owner, pinned: pinned, folders: folders)) }
        } else if !pinned.isEmpty || !folders.isEmpty {
            // Claimed over any it had parked, as a restore replaces them
            parkedPins.removeAll { Self.same($0.account, account) }
            return
        }
        let parked = parkedPins.firstIndex { Self.same($0.account, account) }.map { parkedPins.remove(at: $0) }
        (pinned, folders) = (parked?.pinned ?? [], parked?.folders ?? [])
    }

    /// Files `card` in folder `id`, out of any other; left where it was should the folder have gone
    public mutating func file(_ card: Card, in id: UUID, for account: Account) {
        keepPins(for: account)
        guard let at = folders.firstIndex(where: { $0.id == id }) else { return }
        unfile(card)
        folders[at].playlists.append(card)
    }

    /// Needs no account, as a playlist may go before the account loads
    public mutating func unfile(_ card: Card) {
        for at in folders.indices { folders[at].playlists.removeAll(where: card.matches) }
    }

    /// So a renamed playlist shows its new title in its folder
    public mutating func retitle(playlist id: String, to title: String) {
        for at in folders.indices {
            for row in folders[at].playlists.indices where folders[at].playlists[row].kind == .playlist && folders[at].playlists[row].id == id {
                folders[at].playlists[row].title = title
            }
        }
    }

    /// The new folder, holding `card` if given, nil for an empty name
    public mutating func addFolder(named name: String, filing card: Card?, for account: Account) -> PlaylistFolder? {
        guard let name = Self.named(name) else { return nil }
        keepPins(for: account)
        if let card { unfile(card) }
        let folder = PlaylistFolder(name: name, playlists: card.map { [$0] } ?? [])
        folders.append(folder)
        return folder
    }

    /// Ignores an empty name
    public mutating func renameFolder(_ id: UUID, to name: String) {
        guard let name = Self.named(name), let at = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[at].name = name
    }

    /// Its playlists go back to Library
    public mutating func removeFolder(_ id: UUID) {
        folders.removeAll { $0.id == id }
    }

    /// Trimmed, nil when nothing is left
    static func named(_ name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Pins or unpins `card` for `account`, answering whether it is now pinned.
    public mutating func togglePin(_ card: Card, for account: Account) -> Bool {
        keepPins(for: account)
        let pinning = !pinned.contains(where: card.matches)
        if pinning { pinned.append(card) } else { pinned.removeAll(where: card.matches) }
        return pinning
    }

    /// Remembers `id`'s order first, dropping the oldest past the cap, its own order is just forgotten
    public mutating func setListSort(_ id: String, by sort: LibrarySort, reversed: Bool) {
        listSorts.removeAll { $0.id == id }
        guard sort != .added || reversed else { return }
        listSorts.insert(ListSort(id: id, by: sort, reversed: reversed), at: 0)
        if listSorts.count > Self.maxListSorts { listSorts.removeLast(listSorts.count - Self.maxListSorts) }
    }

    /// By handle, as two accounts of one person may share a name; by name only between accounts without channels.
    public static func same(_ a: Account?, _ b: Account?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.handle == nil && b.handle == nil ? a.name == b.name : a.handle == b.handle
    }

    public init(from decoder: any Decoder) throws {
        try self.init(from: decoder, over: Settings(), fallbackMetered: true)
    }

    /// Reads each setting on its own over `base`, so one the file lacks or cannot read keeps its value there
    init(from decoder: any Decoder, over base: Settings, fallbackMetered: Bool = false) throws {
        self = base
        let file = try decoder.container(keyedBy: CodingKeys.self)
        file.read(&muted, .muted)
        file.read(&quality, .quality)
        // Older versions had the one quality for every network
        if !file.read(&meteredQuality, .meteredQuality), fallbackMetered {
            meteredQuality = quality
        }
        // Older versions kept it as on or off, which is Normal or Off.
        if !file.read(&normalise, .normalise), let on = try? file.decodeIfPresent(Bool.self, forKey: .normalise) {
            normalise = on ? .normal : .off
        }
        file.read(&crossfade, .crossfade)
        file.read(&crossfadeSeconds, .crossfadeSeconds)
        file.read(&crossfadeCurve, .crossfadeCurve)
        // Outside the lengths offered, the nearer end of them.
        crossfadeSeconds = min(max(crossfadeSeconds, Self.crossfadeLengths[0]), Self.crossfadeLengths[Self.crossfadeLengths.count - 1])
        file.read(&automix, .automix)
        file.read(&fadeOnSkip, .fadeOnSkip)
        file.read(&skipSilence, .skipSilence)
        file.read(&lossless, .lossless)
        // One by one, so a kind unknown here loses only itself
        if let categories: [SegmentCategory] = file.readEach(.skipSegments) { skipSegments = Set(categories) }
        file.read(&pauseOnUnplug, .pauseOnUnplug)
        file.read(&pauseAtZeroVolume, .pauseAtZeroVolume)
        file.read(&resumeOnOpen, .resumeOnOpen)
        file.read(&audioCacheBytes, .audioCacheBytes) { Self.audioCacheSizes.contains($0) }
        file.read(&speed, .speed) { Self.speeds.contains($0) }
        file.read(&autoplay, .autoplay)
        file.read(&avoidQueueDuplicates, .avoidQueueDuplicates)
        file.read(&tapKeepsQueue, .tapKeepsQueue)
        file.read(&radioMaxMinutes, .radioMaxMinutes) { Self.radioLengths.contains($0) }
        file.read(&radioSongsOnly, .radioSongsOnly)
        file.read(&shuffle, .shuffle)
        file.read(&repeatMode, .repeatMode)
        file.read(&equaliserEnabled, .equaliserEnabled)
        if let gains = try? file.decodeIfPresent([Float].self, forKey: .equaliserGains), let gains = Self.equaliserGains(gains) {
            equaliserGains = gains
        }
        if let presets: [EqualiserPreset] = file.readEach(.equaliserPresets) {
            equaliserPresets = presets.filter {
                !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.gains.count == Self.equaliserFrequencies.count
            }.prefix(Self.maxEqualiserPresets).map { EqualiserPreset(name: $0.name, gains: Self.inRange($0.gains)) }
        }
        if let profiles: [HeadphoneProfile] = file.readEach(.headphoneProfiles) {
            headphoneProfiles = profiles.filter { $0.gains.count == Self.equaliserFrequencies.count }.suffix(Self.maxHeadphoneProfiles)
                .map { HeadphoneProfile(device: $0.device, name: $0.name, gains: Self.inRange($0.gains), on: $0.on) }
        }
        // Older versions kept it as on or off, which is Medium or Off.
        if !file.read(&crossfeed, .crossfeed), let on = try? file.decodeIfPresent(Bool.self, forKey: .crossfeed) {
            crossfeed = on ? .medium : .off
        }
        file.read(&widen, .widen)
        file.read(&mono, .mono)
        file.read(&balance, .balance)
        balance = min(max(balance, -1), 1)
        file.read(&reverb, .reverb)
        file.read(&reverbMix, .reverbMix)
        reverbMix = min(max(reverbMix, 0), 1)
        file.read(&youtubeHistory, .youtubeHistory)
        file.read(&historyPaused, .historyPaused)
        file.read(&playCountsAfter, .playCountsAfter) { Self.playCountDelays.contains($0) }
        file.read(&scrobblePercent, .scrobblePercent) { Self.scrobblePercents.contains($0) }
        file.read(&lastFMLove, .lastFMLove)
        file.read(&ratingButtons, .ratingButtons)
        file.read(&showsTimeRemaining, .showsTimeRemaining)
        file.read(&skipDisliked, .skipDisliked)
        // Over the cap, the first shown
        if let actions: [PlayerAction] = file.readEach(.playerButtons) {
            playerButtons = Set(PlayerAction.allCases.filter(actions.contains).prefix(Self.maxPlayerButtons))
        }
        file.read(&look, .look)
        file.read(&accent, .accent)
        file.read(&animatedArt, .animatedArt)
        // Older versions kept it as on or off, on being under each line
        if !file.read(&lyricsTranslation, .lyricsTranslation), let on = try? file.decodeIfPresent(Bool.self, forKey: .lyricsTranslation) {
            lyricsTranslation = on ? .under : .off
        }
        file.read(&lyricsRomanisation, .lyricsRomanisation)
        file.read(&lyricsOffsetTenths, .lyricsOffsetTenths) { (-LyricsPick.maxTenths...LyricsPick.maxTenths).contains($0) }
        file.read(&fillCensoredLyrics, .fillCensoredLyrics)
        file.read(&lyricPeek, .lyricPeek)
        file.read(&premiumAccount, .premiumAccount)
        file.read(&noPremium, .noPremium)
        file.read(&downloadQuality, .downloadQuality)
        file.read(&downloadOnWiFiOnly, .downloadOnWiFiOnly)
        file.read(&smartDownloads, .smartDownloads)
        file.read(&smartDownloadCount, .smartDownloadCount) { (1...200).contains($0) }
        file.read(&foldToScrub, .foldToScrub)
        file.read(&startTab, .startTab)
        file.read(&keepScreenOn, .keepScreenOn)
        file.read(&account, .account)
        if let pins: [Card] = file.readEach(.pinned) { pinned = pins }
        if let read: [PlaylistFolder] = file.readEach(.folders) { folders = read }
        file.read(&pinsAccount, .pinsAccount)
        if let parked: [ParkedPins] = file.readEach(.parkedPins) { parkedPins = parked }
        // Older versions pinned playlists alone, by ID, for the account then signed in; Library's cards title them.
        if pinned.isEmpty, let ids = try? file.decodeIfPresent([String].self, forKey: .pinned), !ids.isEmpty {
            // Liked music titled here, as Library's grid no longer lists it
            pinned = ids.map { Card(kind: .playlist, id: $0, title: $0 == BuiltInPlaylist.likedMusic ? String(localized: "Liked music") : "") }
            pinsAccount = account
        }
        if let artists: [ArtistRef] = file.readEach(.blockedArtists) { blockedArtists = artists }
        if let artists: [ArtistRef] = file.readEach(.sparedArtists) { sparedArtists = artists }
        if let songs: [Card] = file.readEach(.blockedSongs) { blockedSongs = songs }
        if let hidden: [Card] = file.readEach(.hiddenFromSpeedDial) { hiddenFromSpeedDial = hidden }
        file.read(&blockAI, .blockAI)
        file.read(&explicitFilter, .explicitFilter)
        file.read(&albumsByArtist, .albumsByArtist)
        // One by one, so a sort unknown here or not offered on its list loses only itself
        if let sorts = try? file.decodeIfPresent([String: String].self, forKey: .librarySorts) {
            librarySorts = sorts.reduce(into: [:]) { kept, pair in
                guard let list = LibraryList(rawValue: pair.key), let sort = LibrarySort(rawValue: pair.value) else { return }
                if list.sorts.contains(sort) { kept[list] = sort }
            }
        }
        // Before the sorts it ordered Library's albums too, read from the file alone, never a restore's base
        if !file.contains(.librarySorts), (try? file.decodeIfPresent(Bool.self, forKey: .albumsByArtist)) == true {
            librarySorts[.albums] = .artist
        }
        // Drop unknown lists on their own so future values don't wipe the rest
        if let reversed: [LibraryList] = file.readEach(.libraryReversed) { libraryReversed = Set(reversed) }
        // Orders lists don't offer, their own and repeated IDs dropped
        if let sorts: [ListSort] = file.readEach(.listSorts) {
            var seen = Set<String>()
            listSorts = Array(sorts.filter {
                LibrarySort.listSorts.contains($0.by) && ($0.by != .added || $0.reversed) && seen.insert($0.id).inserted
            }.prefix(Self.maxListSorts))
        }
        file.read(&libraryLayout, .libraryLayout)
        file.read(&oldestFirstShows, .oldestFirstShows)
        file.read(&hidesListened, .hidesListened)
        file.read(&hidesPodcasts, .hidesPodcasts)
        file.read(&showsHomeChips, .showsHomeChips)
        file.read(&collapsesBar, .collapsesBar)
        file.read(&newReleases, .newReleases)
        file.read(&haptics, .haptics)
        file.read(&swipeRight, .swipeRight)
        file.read(&swipeLeft, .swipeLeft)
        file.readOptional(&contentLanguage, .contentLanguage, valid: YouTubeLocale.isValidLanguage)
        file.readOptional(&contentRegion, .contentRegion, valid: YouTubeLocale.isValidRegion)
        file.read(&discordEnabled, .discordEnabled)
        file.read(&discordDisplay, .discordDisplay)
        file.read(&discordShowWhenPaused, .discordShowWhenPaused)
        file.read(&discordShowButton, .discordShowButton)
        file.read(&discordHideEpisodes, .discordHideEpisodes)
        file.read(&discordStatus, .discordStatus)
        file.read(&discordAppName, .discordAppName)
        file.read(&jamName, .jamName) { $0.utf8.count <= 64 && !JamInvite.isPrivateText($0) }
    }

    /// Throws for anything but an object
    static func namesAny(_ decoder: any Decoder) throws -> Bool {
        try !decoder.container(keyedBy: CodingKeys.self).allKeys.isEmpty
    }

    /// The sliders' range, as a backup's huge gains would overflow to infinity, which JSON can't save
    private static func inRange(_ gains: [Float]) -> [Float] {
        gains.map { min(max($0, -12), 12) }
    }

    /// Older versions' six bands interpolated in log frequency onto the ten, to the whole dB the sliders step in so
    /// old presets land on the new ones, nil for any other count
    static func equaliserGains(_ gains: [Float]) -> [Float]? {
        let gains = inRange(gains)
        if gains.count == equaliserFrequencies.count { return gains }
        let old: [Double] = [60, 150, 400, 1_000, 2_400, 15_000]
        guard gains.count == old.count else { return nil }
        return equaliserFrequencies.map { centre in
            let hz = Double(centre)
            let db: Float = switch old.count(where: { $0 <= hz }) {
            case 0: gains[0]
            case old.count: gains[old.count - 1]
            case let i:
                gains[i - 1] + (gains[i] - gains[i - 1]) * Float(log(hz / old[i - 1]) / log(old[i] / old[i - 1]))
            }
            // Adding 0 turns a rounded -0 into 0.
            return db.rounded() + 0
        }
    }
}

/// An element of a list, nil where it won't decode.
package struct Readable<Value: Decodable>: Decodable {
    package let value: Value?

    package init(from decoder: any Decoder) {
        value = try? decoder.singleValueContainer().decode(Value.self)
    }
}

extension KeyedDecodingContainer {
    /// Overwrites `value` with the key's when present, readable and `valid`.
    @discardableResult
    func read<T: Decodable>(_ value: inout T, _ key: Key, valid: (T) -> Bool = { _ in true }) -> Bool {
        if let decoded = try? decodeIfPresent(T.self, forKey: key), valid(decoded) {
            value = decoded
            return true
        }
        return false
    }

    func readOptional<T: Decodable>(_ value: inout T?, _ key: Key, valid: (T) -> Bool) {
        if let decoded = try? decodeIfPresent(T.self, forKey: key), valid(decoded) { value = decoded }
    }

    /// One by one so a bad element loses only itself, nil without the key
    func readEach<T: Decodable>(_ key: Key) -> [T]? {
        (try? decodeIfPresent([Readable<T>].self, forKey: key))?.compactMap(\.value)
    }
}
