import Foundation
import YTMCore

/// Albums, playlists and smart downloads, and the pages that show what is downloaded.
extension Downloads {
    /// Smart picks are renewed once a day, as YouTube Music's are. Playlists load whole then too, for changes a stamp misses
    static let refreshEvery: TimeInterval = 24 * 60 * 60
    /// A failed sync is due again in an hour, unless a check finds the playlist changed sooner
    private static var dueInAnHour: Date { .now.addingTimeInterval(60 * 60 - refreshEvery) }
    /// YouTube can answer with the old list just after an edit, so an edited playlist is left alone this long
    static let editSettles = Duration.seconds(60)
    /// Smart downloads mix the latest plays with radios of this many of them.
    static let smartSeeds = 3
    /// The Downloads page's own sections, which the app finds by title to give their rows extra actions
    public static var songsTitle: String { String(localized: "Songs") }
    public static var failedTitle: String { String(localized: "Couldn't download") }
    public static var savedTitle: String { String(localized: "Saved while playing") }

    public static func isDownloadable(_ route: Route) -> Bool {
        switch route {
        case .album, .playlist: true
        default: false
        }
    }

    /// Failed songs don't count as done, so an album missing one reads as incomplete, never downloaded.
    public func state(of route: Route) -> DownloadState {
        if fetching.contains(route) { return .waiting }
        guard let tally = tally(of: route) else { return .none }
        guard tally.done < tally.count else { return .downloaded }
        guard tally.done + tally.failed < tally.count else { return .incomplete }
        guard canDownload else { return .waiting }
        _ = progressRevision
        // Only this collection's songs' boxes are read, so other songs' steps don't redraw its views.
        let partial = progress.reduce(0.0) { tally.ids.contains($1.key) ? $0 + $1.value.fraction : $0 }
        return .downloading((Double(tally.done) + partial) / Double(tally.count))
    }

    /// Nil for another account's list, which downloading this one's then replaces
    private func collection(of route: Route) -> DownloadedCollection? {
        guard let held = index.collections.first(where: { $0.route == route }) else { return nil }
        // The account is read only for a list with an owner, so other lists' views don't follow every setting
        return held.owner != nil && held.isAnother(than: settings.value.account) ? nil : held
    }

    /// Worked out once per change to the index or failed songs rather than at every step of a download.
    /// Reading `revision` keeps views showing it observing those changes even when the tally is kept.
    private func tally(of route: Route) -> CollectionTally? {
        if tallies.revision != revision { tallies = (revision, [:]) }
        guard let tracks = collection(of: route)?.tracks else { return nil }
        if let tally = tallies.byRoute[route] { return tally }
        var ids = Set<String>()
        ids.reserveCapacity(tracks.count)
        var (done, failedCount) = (0, 0)
        for track in tracks {
            ids.insert(track.id)
            if index.songs[track.id] != nil || files.holds(track.id) {
                done += 1
            } else if failed[track.id] != nil {
                failedCount += 1
            }
        }
        let tally = CollectionTally(ids: ids, done: done, failed: failedCount, count: tracks.count)
        tallies.byRoute[route] = tally
        return tally
    }

    /// A playlist page shows its songs a batch at a time, so only the batches still to come are asked for.
    public func download(_ page: Page, from route: Route) async {
        guard let header = page.header, Self.isDownloadable(route), state(of: route) == .none else { return }
        let account = settings.value.account
        let tracks: [Track]? = if page.more == nil {
            page.headerTracks
        } else if case .tracks? = page.more, !page.headerTracks.isEmpty {
            await fetchRemainingTracks(of: page, route: route)
        } else {
            await fetchTracks(of: route) { try await Self.fetchTracks(of: route, using: music) }
        }
        add(route, title: header.title, subtitle: header.subtitle, thumbnail: header.thumbnail, tracks: tracks, for: account)
    }

    public func download(_ card: Card) async {
        guard let route = card.route, Self.isDownloadable(route), state(of: route) == .none else { return }
        let account = settings.value.account
        let tracks = await fetchTracks(of: route) { try await Self.fetchTracks(of: route, using: music) }
        add(route, title: card.title, subtitle: card.subtitle, thumbnail: card.thumbnail, tracks: tracks, for: account)
    }

    public func remove(_ route: Route) {
        fetching.remove(route)
        index.collections.removeAll { $0.route == route }
        if Self.isSyncable(route), collectionSynced.removeValue(forKey: route) != nil {
            saveCollectionSync()
        }
        changed()
        pruneDueArtwork()
    }

    /// Keeps an account's lists its own once its handle changes
    public func accountRenamed(from old: Account, to new: Account) {
        guard !Settings.same(old, new) else { return }
        let renamed = index.collections.indices.filter { index.collections[$0].owner != nil && !index.collections[$0].isAnother(than: old) }
        // None before the index loads, which an empty one mustn't replace
        guard !renamed.isEmpty else { return }
        for at in renamed { index.collections[at].owner = new }
        saveNow()
    }

    /// Keeps a downloaded Liked music in step with likes straight away, rather than at the next sync.
    func rated(_ track: Track, _ rating: Rating) {
        edit(.likedSongs) { tracks in
            tracks.removeAll { $0.id == track.id }
            guard rating == .like else { return }
            // The row's copy still holds its list's old rating, which is saved now
            var liked = track
            liked.rating = .like
            tracks.insert(liked, at: 0)
        }
    }

    /// Songs saved to a playlist in Lily, last until YouTube's own order loads
    public func add(_ tracks: [Track], to route: Route) {
        edit(route) { held in
            let ids = Set(held.map(\.id))
            held += tracks.filter { !ids.contains($0.id) }
        }
    }

    /// Takes the order of the page edited and drops only `removed`, as the page may lack songs an Undo still holds or
    /// a sync brought since
    public func update(_ route: Route, to shown: [Track], removing removed: [Track] = []) {
        edit(route) { held in
            let gone = Set((shown + removed).map(\.id))
            held = shown + held.filter { !gone.contains($0.id) }
        }
    }

    /// Brings a downloaded playlist in step with an edit made in Lily, with nothing to load
    private func edit(_ route: Route, _ change: (inout [Track]) -> Void) {
        guard let at = index.collections.firstIndex(where: { $0.route == route }),
              index.collections[at].syncs(for: settings.value.account) else { return }
        var collection = index.collections[at]
        change(&collection.tracks)
        collectionsEdited[route] = .now
        guard collection.tracks != index.collections[at].tracks else { return }
        collection.stamp = nil
        index.collections[at] = collection
        changed()
    }

    /// Nil when nothing is downloaded or on its way. Kept until the index, failed songs or the network
    /// change. A download finishing only changes the order of the newest songs.
    public var page: Page? {
        let key = PageKey(revision: revision, canDownload: canDownload, online: online, account: settings.value.account)
        if let builtPage, builtPage.key == key { return builtPage.page }
        let page = buildPage()
        builtPage = (key, page)
        return page
    }

    private func buildPage() -> Page? {
        let played = saved.filter { !wantedIDs.contains($0.id) && !files.holds($0.id) }
        guard !isEmpty || !played.isEmpty else { return nil }
        var held: [Track] = []
        var coming: [Track] = []
        var failedTracks: [Track] = []
        let downloads = latestDownloads
        for position in downloads.missing {
            let track = wanted[position]
            if files.holds(track.id) {
                held.append(track)
            } else if failed[track.id] == nil {
                coming.append(track)
            } else if !cleared.contains(track.id) {
                failedTracks.append(track)
            }
        }
        let songs = held.isEmpty ? downloads.tracks : downloads.tracks + held
        let account = settings.value.account
        let cards = index.collections.compactMap { $0.isAnother(than: account) ? nil : $0.card }
        // Downloaded songs first, so the header's Play and Shuffle play only what is on the phone. The app draws the
        // albums and playlists above them, so a long list of songs never buries them.
        let sections = [
            Section.tracks(Self.songsTitle, songs, mode: .section),
            Section.tracks(status(coming.count), coming, mode: .section),
            Section.tracks(Self.failedTitle, failedTracks, mode: .section),
            Section.cards(String(localized: "Albums and playlists"), cards, layout: .carousel),
            Section.tracks(Self.savedTitle, played, mode: .section),
        ].compactMap(\.self)
        let meta = isEmpty ? "" : "\(Formatting.songs(songs.count)) • \(Formatting.fileSize(bytes(with: held)))"
        return Page(header: PageHeader(title: String(localized: "Downloads"), meta: meta), sections: sections)
    }

    /// A downloaded album or playlist, or an artist's downloads, as the phone holds it, for when YouTube can't be reached.
    public func page(for route: Route) -> Page? {
        _ = revision
        if case .artist(let id) = route { return artistPage(id) }
        guard let collection = collection(of: route) else { return nil }
        let tracks = collection.tracks.filter { index.songs[$0.id] != nil || files.holds($0.id) }
        guard !tracks.isEmpty else { return nil }
        let album = if case .album = route { true } else { false }
        let header = PageHeader(
            label: album ? String(localized: "Album") : String(localized: "Playlist"), title: collection.title,
            subtitle: collection.subtitle, meta: Formatting.songs(tracks.count), thumbnail: collection.thumbnail
        )
        return Page(header: header, sections: [.tracks(TrackSection(title: "", tracks: tracks, mode: .section, numbered: album))])
    }

    /// Offline only, as this is just part of their page, so a load that fails online still says so
    private func artistPage(_ id: String) -> Page? {
        guard online == false else { return nil }
        let isTheirs = { (track: Track) in track.artists.contains { $0.id == id } }
        let songs = latestDownloads.tracks.filter(isTheirs) + heldAsFiles.filter(isTheirs)
        guard let name = songs.first?.artists.first(where: { $0.id == id })?.name else { return nil }
        let ids = Set(songs.map(\.id))
        let albums = index.collections.compactMap { collection -> Card? in
            guard case .album = collection.route, collection.tracks.contains(where: { ids.contains($0.id) }) else { return nil }
            return collection.card
        }
        let sections = [
            Section.tracks(Self.songsTitle, songs, mode: .section),
            Section.cards(String(localized: "Albums"), albums, layout: .carousel),
        ].compactMap(\.self)
        let header = PageHeader(label: String(localized: "Artist"), title: name, meta: Formatting.songs(songs.count))
        return Page(header: header, sections: sections)
    }

    /// Albums are immutable so only playlists re-sync
    private static func isSyncable(_ route: Route) -> Bool {
        if case .album = route { return false }
        return true
    }

    /// Last sync time for `route`, falling back to the legacy whole-index timestamp from older builds
    func syncDate(of route: Route) -> Date? {
        collectionSynced[route] ?? index.collectionsSynced
    }

    /// YouTube's own mixes can differ at every load, so they wait for the daily one
    private nonisolated static func isChecked(_ route: Route) -> Bool {
        guard case .playlist(let id) = route else { return false }
        return !id.hasPrefix("RD")
    }

    /// Syncs playlists that changed on YouTube and picks smart downloads afresh when due.
    func refreshIfDue() {
        guard canDownload, !held, !indexHeld, refreshing == nil else { return }
        let checking = checksPlaylists
        checksPlaylists = false
        collectionsEdited = collectionsEdited.filter { $0.value.duration(to: .now) < Self.editSettles }
        let account = settings.value.account
        let syncing = index.collections.compactMap { collection -> CollectionSync? in
            let route = collection.route
            guard collectionsEdited[route] == nil, collection.syncs(for: account) else { return nil }
            let due = Self.isSyncable(route) && Self.isDue(syncDate(of: route))
            return due || checking && Self.isChecked(route) ? CollectionSync(held: collection, due: due) : nil
        }
        let picking = settings.value.smartDownloads && Self.isDue(index.smartRefreshed)
        guard !syncing.isEmpty || picking else { return }
        refreshing = Task { [weak self] in
            let again = await self?.refresh(syncing) ?? false
            guard let self, !Task.isCancelled else { return }
            refreshing = nil
            if again || checksPlaylists { refreshIfDue() }
        }
    }

    /// Only a full, non-empty answer replaces a list, so a bad connection never loses a download.
    /// Returns true if the smart settings changed meanwhile, so the picks are due again.
    private func refresh(_ syncing: [CollectionSync]) async -> Bool {
        let account = settings.value.account
        let fetched = await Self.fetchChanged(syncing, using: music)
        // Another account's answer never lands in this one's lists
        guard !Task.isCancelled, Settings.same(account, settings.value.account) else {
            checksPlaylists = true
            return false
        }
        // Nothing changed, so nothing is saved
        guard !fetched.isEmpty || settings.value.smartDownloads && Self.isDue(index.smartRefreshed) else { return false }
        if !fetched.isEmpty {
            var anyFailed = false
            // Set once below, as each set works out every wanted song again
            var next = index
            for (held, stamp, tracks, loaded, whole) in fetched {
                let route = held.route
                guard let at = next.collections.firstIndex(where: { $0.route == route }) else { continue }
                // Edited here meanwhile, so the answer may lack that
                guard next.collections[at].tracks == held.tracks else {
                    anyFailed = true
                    continue
                }
                guard let tracks, !tracks.isEmpty else {
                    // Only this playlist retries in an hour, sparing every healthy one from hourly re-syncs
                    collectionSynced[route] = Self.dueInAnHour
                    anyFailed = true
                    continue
                }
                var synced = next.collections[at]
                if loaded {
                    synced.sync(tracks, whole: whole, stamp: stamp, songs: next.songs)
                } else {
                    // The same songs as counted, so none were unlisted
                    (synced.stamp, synced.unlisted) = (stamp, synced.unlisted ?? 0)
                }
                if route.isPerAccount { synced.owner = account }
                if next.collections[at] != synced { next.collections[at] = synced }
                if loaded { collectionSynced[route] = .now }
                if let thumbnail = synced.thumbnail { collectionArtworkDue.insert(thumbnail) }
            }
            if !anyFailed { next.collectionsSynced = .now }
            if !anyFailed || next.wantedGeneration != index.wantedGeneration { index = next }
            saveNow()
            saveCollectionSync()
            keepCollectionArtwork()
        }
        var again = false
        // Read afresh, as the setting may have changed while collections synced.
        if settings.value.smartDownloads, Self.isDue(index.smartRefreshed) {
            let (enabled, count) = (settings.value.smartDownloads, settings.value.smartDownloadCount)
            let picks = await smartPicks(count)
            guard !Task.isCancelled else { return false }
            if settings.value.smartDownloads != enabled || settings.value.smartDownloadCount != count {
                again = true
            } else if let picks {
                index.smart = picks.map(\.unrated)
                index.smartRefreshed = .now
            } else {
                index.smartRefreshed = Self.dueInAnHour
            }
        }
        clearAllFailures()
        changed()
        return again
    }

    /// Recent plays mixed with radios of the latest few, as YouTube Music's are. Nil, keeping the
    /// last picks, if nothing has played yet or a radio fails.
    private func smartPicks(_ count: Int) async -> [Track]? {
        // Before seeding, so no blocked artist's radio is asked for.
        // Episodes aren't music
        let played = history.history.tracks.leavingOut(settings.blocked).filter { !$0.isEpisode }
        guard !played.isEmpty else { return nil }
        let music = music
        let radios = await withTaskGroup(of: [Track]?.self) { group in
            for seed in played.lazy.filter(\.seedsRadio).prefix(Self.smartSeeds) {
                group.addTask { try? await music.radio(videoId: seed.id) }
            }
            var radios: [[Track]?] = []
            for await radio in group { radios.append(radio) }
            return radios
        }
        guard radios.allSatisfy({ $0 != nil }) else { return nil }
        // Read again, as an artist may have been blocked while the radios loaded.
        let blocked = settings.blocked
        let lists = ([Array(played.prefix(count))] + radios.compactMap(\.self)).map { $0.leavingOut(blocked) }
        return Self.interleave(lists, count: count)
    }

    /// Takes from each list in turn, once per song, up to `count`.
    static func interleave(_ lists: [[Track]], count: Int) -> [Track] {
        var picks: [Track] = []
        picks.reserveCapacity(count)
        var seen = Set<String>()
        seen.reserveCapacity(count)
        for row in 0..<(lists.map(\.count).max() ?? 0) {
            guard picks.count < count else { break }
            for list in lists where row < list.count && picks.count < count {
                if seen.insert(list[row].id).inserted { picks.append(list[row]) }
            }
        }
        return picks
    }

    private func add(_ route: Route, title: String, subtitle: String, thumbnail: String?, tracks: [Track]?, for account: Account?) {
        // Switched as it loaded, so it mustn't replace the new account's
        guard let tracks, !route.isPerAccount || account == nil || Settings.same(account, settings.value.account) else { return }
        guard !tracks.isEmpty else {
            toasts.yield(String(localized: "Nothing to download here"))
            return
        }
        index.collections.removeAll { $0.route == route }
        let owner = route.isPerAccount ? account : nil
        index.collections.insert(
            DownloadedCollection(route: route, title: title, subtitle: subtitle, thumbnail: thumbnail, tracks: tracks, owner: owner), at: 0
        )
        if Self.isSyncable(route) {
            collectionSynced[route] = .now
            saveCollectionSync()
        }
        if let thumbnail { collectionArtworkDue.insert(thumbnail) }
        changed()
        keepCollectionArtwork()
        announce(title)
    }

    /// Drops artwork no longer wanted and cancels an in-flight batch whose cover was removed
    func pruneDueArtwork() {
        guard !collectionArtworkDue.isEmpty || collectionArtworkTask != nil else { return }
        let valid = keptArtwork
        collectionArtworkDue.formIntersection(valid)
        if collectionArtworkTask != nil, !collectionArtworkActive.isSubset(of: valid) {
            cancelCollectionArtwork()
            keepCollectionArtwork()
        }
    }

    func cancelCollectionArtwork() {
        collectionArtworkGeneration += 1
        collectionArtworkTask?.cancel()
        collectionArtworkTask = nil
        collectionArtworkActive.removeAll()
    }

    /// Albums', playlists' and adopted songs' covers, respecting Wi-Fi-only settings and skipping already-saved covers
    func keepCollectionArtwork() {
        guard canDownload, collectionArtworkTask == nil, !collectionArtworkDue.isEmpty else { return }
        let asked = collectionArtworkDue
        let covers = Array(asked)
        let folder = store.downloads
        let hook = keepCoversHook
        collectionArtworkGeneration += 1
        let generation = collectionArtworkGeneration
        collectionArtworkActive = asked
        collectionArtworkTask = Task { [weak self] in
            let kept = if let hook { await hook(covers, folder) } else { await Self.keepCovers(covers, in: folder) }
            guard let self, collectionArtworkGeneration == generation else { return }
            collectionArtworkTask = nil
            collectionArtworkActive.removeAll()
            collectionArtworkDue.subtract(kept)
            collectionArtworkDue.formIntersection(keptArtwork)
            guard !Task.isCancelled else { return }
            if collectionArtworkDue.contains(where: { !asked.contains($0) }) {
                keepCollectionArtwork()
            }
        }
    }

    @concurrent
    private static func keepCovers(_ covers: [String], in folder: URL) async -> [String] {
        var kept: [String] = []
        kept.reserveCapacity(covers.count)
        await covers.concurrently(3) { cover -> String? in
            guard !Task.isCancelled else { return nil }
            await ImagePipeline.shared.keep(cover, in: folder)
            guard !Task.isCancelled, ImagePipeline.shared.hasKept(cover, in: folder) else { return nil }
            return cover
        } take: { cover in
            if let cover { kept.append(cover) }
            return !Task.isCancelled
        }
        return kept
    }

    /// Continues a partly loaded playlist from `page.more` instead of refetching batch 1
    private func fetchRemainingTracks(of first: Page, route: Route) async -> [Track]? {
        await fetchTracks(of: route) {
            var page = first
            while case .tracks? = page.more {
                let step = try await music.loadStep(page)
                // Stopped, so the rest isn't missed
                guard fetching.contains(route) else { break }
                guard step.whole else {
                    throw YTMError(.network, String(localized: "Couldn't load the rest of this playlist"))
                }
                page = step.page
            }
            return page.headerTracks
        }
    }

    /// A playlist to compare with YouTube's, loaded whole however it compares when `due`
    private struct CollectionSync: Sendable {
        let held: DownloadedCollection
        let due: Bool
    }

    /// `loaded` false when a stamp alone showed the songs held are YouTube's, `whole` when the list wasn't cut short
    private typealias SyncedCollection = (held: DownloadedCollection, stamp: PlaylistStamp?, tracks: [Track]?, loaded: Bool, whole: Bool)

    private struct CollectionSyncEntry: Codable, Sendable {
        let route: Route
        let syncedAt: Date
    }

    private nonisolated static let collectionSyncQueue = JSONFileQueue(label: "Lily.Downloads.collectionSync")

    var collectionSyncFile: URL {
        store.downloads.appending(path: "collection-sync.json", directoryHint: .notDirectory)
    }

    func saveCollectionSync() {
        let valid = Set(index.collections.map(\.route))
        collectionSynced = collectionSynced.filter { valid.contains($0.key) }
        let entries = collectionSynced.map { CollectionSyncEntry(route: $0.key, syncedAt: $0.value) }
        Self.collectionSyncQueue.save(entries.isEmpty ? nil : entries, to: collectionSyncFile)
    }

    @concurrent
    static func readCollectionSync(from file: URL) async -> [Route: Date] {
        await collectionSyncQueue.load(file, as: [Readable<CollectionSyncEntry>].self) { decoded in
            Dictionary(decoded.compactMap(\.value).map { ($0.route, $0.syncedAt) }, uniquingKeysWith: { _, latest in latest })
        } ?? [:]
    }

    /// Shows the album or playlist as waiting meanwhile, so a second tap doesn't ask again.
    private func fetchTracks(of route: Route, _ load: @MainActor () async throws -> [Track]) async -> [Track]? {
        fetching.insert(route)
        do {
            let tracks = try await load()
            // Nil if Stop downloading took it off meanwhile.
            return fetching.remove(route) == nil ? nil : tracks
        } catch let cut as PlaylistCutShort {
            // The next daily sync adds any it lacks
            return fetching.remove(route) == nil ? nil : cut.tracks
        } catch {
            if fetching.remove(route) != nil {
                toasts.yield(String(localized: "Couldn't download: \(sentence(for: error))"))
            }
            return nil
        }
    }

    @concurrent
    private static func fetchChanged(_ syncing: [CollectionSync], using music: any MusicService) async -> [SyncedCollection] {
        var results: [SyncedCollection] = []
        await syncing.concurrently(3) { sync -> SyncedCollection? in
            guard !Task.isCancelled else { return nil }
            var stamp: PlaylistStamp?
            // Before the songs, so a change between the two shows next time
            if case .playlist(let id) = sync.held.route, Self.isChecked(sync.held.route) { stamp = try? await music.playlistStamp(id) }
            if !sync.due {
                guard let stamp, stamp != sync.held.stamp else { return nil }
                if stamp.matches(sync.held.tracks) { return (sync.held, stamp, sync.held.tracks, false, true) }
            }
            do {
                return (sync.held, stamp, try await Self.fetchTracks(of: sync.held.route, using: music), true, true)
            } catch let cut as PlaylistCutShort {
                return (sync.held, stamp, cut.tracks, true, false)
            } catch {
                return (sync.held, stamp, nil, true, true)
            }
        } take: { result in
            if let result { results.append(result) }
            return !Task.isCancelled
        }
        return results
    }

    private nonisolated static func fetchTracks(of route: Route, using music: any MusicService) async throws -> [Track] {
        if case .playlist(let id) = route { return try await music.wholePlaylistTracks(id) }
        return try await music.page(route, sorts: [:]).headerTracks
    }

    private func status(_ count: Int) -> String {
        if canDownload { return String(localized: "Downloading \(count) songs") }
        return online == true ? String(localized: "Waiting for Wi-Fi") : String(localized: "Waiting for a connection")
    }

    /// A date ahead of the clock is due too, as the clock was put back since
    private static func isDue(_ last: Date?) -> Bool {
        last.map { !(0..<refreshEvery).contains(-$0.timeIntervalSinceNow) } ?? true
    }
}
