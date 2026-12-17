import Foundation
import YTMCore

/// Albums, playlists and smart downloads, and the pages that show what is downloaded.
extension Downloads {
    /// Collections and smart picks are brought up to date once a day, as YouTube Music's are.
    static let refreshEvery: TimeInterval = 24 * 60 * 60
    /// A failed sync is due again in an hour, not every return
    private static var dueInAnHour: Date { .now.addingTimeInterval(60 * 60 - refreshEvery) }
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

    /// Worked out once per change to the index or failed songs rather than at every step of a download.
    /// Reading `revision` keeps views showing it observing those changes even when the tally is kept.
    private func tally(of route: Route) -> CollectionTally? {
        if tallies.revision != revision { tallies = (revision, [:]) }
        if let tally = tallies.byRoute[route] { return tally }
        guard let tracks = index.collections.first(where: { $0.route == route })?.tracks else { return nil }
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
        let tracks: [Track]? = if page.more == nil {
            page.headerTracks
        } else if case .tracks? = page.more, !page.headerTracks.isEmpty {
            await fetchRemainingTracks(of: page, route: route)
        } else {
            await fetchTracks(of: route)
        }
        add(route, title: header.title, subtitle: header.subtitle, thumbnail: header.thumbnail, tracks: tracks)
    }

    public func download(_ card: Card) async {
        guard let route = card.route, Self.isDownloadable(route), state(of: route) == .none else { return }
        add(route, title: card.title, subtitle: card.subtitle, thumbnail: card.thumbnail, tracks: await fetchTracks(of: route))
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

    /// Keeps a downloaded Liked music in step with likes straight away, rather than at the daily sync.
    func rated(_ track: Track, _ rating: Rating) {
        guard let at = index.collections.firstIndex(where: { $0.route == .likedSongs }) else { return }
        index.collections[at].tracks.removeAll { $0.id == track.id }
        if rating == .like {
            // The row's copy still holds its list's old rating, which is saved now
            var liked = track
            liked.rating = .like
            index.collections[at].tracks.insert(liked, at: 0)
        }
        changed()
    }

    /// Nil when nothing is downloaded or on its way. Kept until the index, failed songs or the network
    /// change. A download finishing only changes the order of the newest songs.
    public var page: Page? {
        let key = PageKey(revision: revision, canDownload: canDownload, online: online)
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
        // Downloaded songs first, so the header's Play and Shuffle play only what is on the phone.
        let sections = [
            Section.tracks(Self.songsTitle, songs, mode: .section),
            Section.tracks(status(coming.count), coming, mode: .section),
            Section.tracks(Self.failedTitle, failedTracks, mode: .section),
            Section.cards(String(localized: "Albums and playlists"), index.collections.compactMap(\.card), layout: .grid),
            Section.tracks(Self.savedTitle, played, mode: .section),
        ].compactMap(\.self)
        let meta = isEmpty ? "" : "\(Formatting.songs(songs.count)) • \(Formatting.fileSize(bytes(with: held)))"
        return Page(header: PageHeader(title: String(localized: "Downloads"), meta: meta), sections: sections)
    }

    /// A downloaded album or playlist as the phone holds it, for when YouTube can't be reached.
    public func page(for route: Route) -> Page? {
        _ = revision
        guard let collection = index.collections.first(where: { $0.route == route }) else { return nil }
        let tracks = collection.tracks.filter { index.songs[$0.id] != nil || files.holds($0.id) }
        guard !tracks.isEmpty else { return nil }
        let album = if case .album = route { true } else { false }
        let header = PageHeader(
            label: album ? String(localized: "Album") : String(localized: "Playlist"), title: collection.title,
            subtitle: collection.subtitle, meta: Formatting.songs(tracks.count), thumbnail: collection.thumbnail
        )
        return Page(header: header, sections: [.tracks(TrackSection(title: "", tracks: tracks, mode: .section, numbered: album))])
    }

    /// Albums are immutable so only playlists re-sync daily
    private static func isSyncable(_ route: Route) -> Bool {
        if case .album = route { return false }
        return true
    }

    /// Last sync time for `route`, falling back to the legacy whole-index timestamp from older builds
    func syncDate(of route: Route) -> Date? {
        collectionSynced[route] ?? index.collectionsSynced
    }

    private var dueCollections: [Route] {
        index.collections.map(\.route).filter { Self.isSyncable($0) && Self.isDue(syncDate(of: $0)) }
    }

    /// Syncs playlists with YouTube and picks smart downloads afresh, each when due.
    func refreshIfDue() {
        guard canDownload, !held, !indexHeld, refreshing == nil else { return }
        let syncing = !dueCollections.isEmpty
        let picking = settings.value.smartDownloads && Self.isDue(index.smartRefreshed)
        guard syncing || picking else { return }
        refreshing = Task { [weak self] in
            let again = await self?.refresh(syncing: syncing) ?? false
            guard let self, !Task.isCancelled else { return }
            refreshing = nil
            if again { refreshIfDue() }
        }
    }

    /// Only a full, non-empty answer replaces a list, so a bad connection never loses a download.
    /// Returns true if the smart settings changed meanwhile, so the picks are due again.
    private func refresh(syncing: Bool) async -> Bool {
        if syncing {
            let fetched = await Self.fetchCollections(dueCollections, using: music)
            guard !Task.isCancelled else { return false }
            var anySynced = false
            var anyFailed = false
            var syncedCovers: [String] = []
            for (route, tracks) in fetched {
                guard let at = index.collections.firstIndex(where: { $0.route == route }) else { continue }
                guard let tracks, !tracks.isEmpty else {
                    // Only this playlist retries in an hour, sparing every healthy one from hourly re-syncs
                    collectionSynced[route] = Self.dueInAnHour
                    anyFailed = true
                    continue
                }
                if index.collections[at].tracks != tracks { index.collections[at].tracks = tracks }
                collectionSynced[route] = .now
                anySynced = true
                if let thumbnail = index.collections[at].thumbnail { syncedCovers.append(thumbnail) }
            }
            if !anyFailed { index.collectionsSynced = .now }
            saveNow()
            saveCollectionSync()
            if anySynced, !syncedCovers.isEmpty {
                // Only queue synced playlist covers missing on disk, leaving unchanged albums alone
                let missing = await Self.missingCovers(syncedCovers, in: store.downloads)
                guard !Task.isCancelled else { return false }
                let currentCovers = Set(index.collections.compactMap(\.thumbnail))
                let stillNeeded = missing.filter { currentCovers.contains($0) }
                if !stillNeeded.isEmpty {
                    collectionArtworkDue.formUnion(stillNeeded)
                    keepCollectionArtwork()
                }
            }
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
                index.smart = picks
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

    private func add(_ route: Route, title: String, subtitle: String, thumbnail: String?, tracks: [Track]?) {
        guard let tracks else { return }
        guard !tracks.isEmpty else {
            toasts.yield(String(localized: "Nothing to download here"))
            return
        }
        index.collections.removeAll { $0.route == route }
        index.collections.insert(DownloadedCollection(route: route, title: title, subtitle: subtitle, thumbnail: thumbnail, tracks: tracks), at: 0)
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
        if !collectionArtworkDue.isEmpty {
            collectionArtworkDue.formIntersection(valid)
        }
        if collectionArtworkTask != nil, !collectionArtworkActive.isSubset(of: valid) {
            collectionArtworkGeneration += 1
            collectionArtworkTask?.cancel()
            collectionArtworkTask = nil
            collectionArtworkActive.removeAll()
            if !collectionArtworkDue.isEmpty { keepCollectionArtwork() }
        }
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
        fetching.insert(route)
        let music = music
        do {
            var page = first
            while fetching.contains(route), case .tracks? = page.more {
                let step = try await music.loadStep(page)
                guard fetching.contains(route) else { return nil }
                guard step.whole else {
                    throw YTMError(.network, String(localized: "Couldn't load the rest of this playlist"))
                }
                page = step.page
            }
            return fetching.remove(route) == nil ? nil : page.headerTracks
        } catch {
            if fetching.remove(route) != nil {
                toasts.yield(String(localized: "Couldn't download: \(sentence(for: error))"))
            }
            return nil
        }
    }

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
    private func fetchTracks(of route: Route) async -> [Track]? {
        fetching.insert(route)
        do {
            let tracks = try await Self.fetchTracks(of: route, using: music)
            // Nil if Stop downloading took it off meanwhile.
            return fetching.remove(route) == nil ? nil : tracks
        } catch {
            if fetching.remove(route) != nil {
                toasts.yield(String(localized: "Couldn't download: \(sentence(for: error))"))
            }
            return nil
        }
    }

    @concurrent
    private static func fetchCollections(
        _ routes: [Route], using music: any MusicService
    ) async -> [(route: Route, tracks: [Track]?)] {
        var results: [(route: Route, tracks: [Track]?)] = []
        results.reserveCapacity(routes.count)
        await routes.concurrently(3) { route -> (route: Route, tracks: [Track]?) in
            guard !Task.isCancelled else { return (route, nil) }
            return (route, try? await Self.fetchTracks(of: route, using: music))
        } take: { result in
            results.append(result)
            return !Task.isCancelled
        }
        return results
    }

    @concurrent
    private static func missingCovers(_ covers: [String], in folder: URL) async -> [String] {
        var seen = Set<String>()
        var missing: [String] = []
        for cover in covers where seen.insert(cover).inserted {
            if !ImagePipeline.shared.hasKept(cover, in: folder) { missing.append(cover) }
        }
        return missing
    }

    private nonisolated static func fetchTracks(of route: Route, using music: any MusicService) async throws -> [Track] {
        if case .playlist(let id) = route { return try await music.wholePlaylistTracks(id) }
        return try await music.page(route, sorts: [:]).headerTracks
    }

    private func status(_ count: Int) -> String {
        if canDownload { return String(localized: "Downloading \(count) songs") }
        return online == true ? String(localized: "Waiting for Wi-Fi") : String(localized: "Waiting for a connection")
    }

    private static func isDue(_ last: Date?) -> Bool {
        last.map { -$0.timeIntervalSinceNow >= refreshEvery } ?? true
    }
}
