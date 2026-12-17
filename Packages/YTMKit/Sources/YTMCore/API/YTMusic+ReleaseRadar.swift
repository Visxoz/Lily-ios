import Foundation

extension YTMusic {
    private struct AlbumDate: Sendable {
        let lastDate: Date
        /// Set only when distinct from the last track, so first reads skip re-browsing the album
        let firstTrack: String?
    }

    @concurrent
    public func savedReleaseRadar() async -> ReleaseRadar {
        var radar = store.load(ReleaseRadar.self, from: .radar) ?? ReleaseRadar()
        // Shown before a read, so trimmed here too
        radar.trim(at: .now)
        return radar
    }

    /// The caller checks who's signed in
    public func saveReleaseRadar(_ radar: ReleaseRadar) {
        store.save(radar, to: .radar)
    }

    /// Keeps reads made before a cancel, stops when offline, `found` given the radar as each read adds to it
    @concurrent
    public func refreshReleaseRadar(
        _ radar: ReleaseRadar, library: Page?, sorts: [LibraryList: LibrarySort], heard: [Track], at now: Date,
        found: @escaping @Sendable (ReleaseRadar) async -> Void = { _ in }
    ) async -> (radar: ReleaseRadar, offline: Bool) {
        var radar = radar
        var offline = false
        var due = radar.due(ReleaseRadar.artists(library: library, heard: heard), at: now)
        let locale = innerTube.currentLocale()
        if !due.isEmpty, library != nil, LibraryList.artists.sortedByYouTube(sorts[.artists, default: .added]),
           let newest = try? await libraryShelf(.artists, [:], fieldMask: FieldMasks.libraryArtists, locale: locale) {
            due = radar.due(ReleaseRadar.artists(library: Self.cardsPage(nil, Renderers.cards(LibraryList.items(newest), context: ItemContext(language: locale.hl))), heard: heard), at: now)
        }
        let before = radar
        // Collaborators share an album lookup even when one artist is known and the other is new
        let albums = CachedReads<String, AlbumDate?>(limit: 128)
        let firstTrackDates = CachedReads<String, Date?>(limit: 128)
        // nil keeps the artist due next time
        await due.concurrently(ReleaseRadar.readsAtOnce) { artist -> (artist: String, cards: [Card]?, released: [String: Date])? in
            do {
                let releases = try await self.latestReleases(of: artist, locale: locale)
                var unseen = Set(before.unseen(releases.map(\.card), of: artist, at: now).map(\.id))
                var byType: [AlbumType: [ArtistRelease]] = [:]
                for release in releases where unseen.remove(release.card.id) != nil {
                    byType[release.type, default: []].append(release)
                }
                let firstReadAt = before.known[artist] == nil ? now : nil
                let dateGroup: @Sendable ([ArtistRelease]) async throws -> [String: Date] = { group in
                    var dates: [String: Date] = [:]
                    var past = 0
                    for release in group where past < 2 {
                        let date = try await self.releaseDate(
                            of: release.card.id, firstReadAt: firstReadAt, locale: locale,
                            albums: albums, firstTrackDates: firstTrackDates
                        )
                        dates[release.card.id] = date
                        // Each kind lists newest first, so two in a row from before the window end its dating
                        past = date.map { ReleaseRadar.isBeforeWindow($0, at: now) } == true ? past + 1 : 0
                    }
                    return dates
                }
                var released: [String: Date] = [:]
                if byType.count == 1, let only = byType.values.first {
                    released = try await dateGroup(only)
                } else if byType.count > 1 {
                    try await withThrowingTaskGroup(of: [String: Date].self) { group in
                        for list in byType.values {
                            group.addTask { try await dateGroup(list) }
                        }
                        for try await dates in group {
                            released.merge(dates) { _, new in new }
                        }
                    }
                }
                return (artist, releases.map(\.card), released)
            } catch {
                return Task.isCancelled || Self.stopsRadarRefresh(error) ? nil : (artist, nil, [:])
            }
        } take: { read in
            if let read {
                let count = radar.releases.count
                radar.note(read.cards, released: read.released, of: read.artist, at: now)
                if radar.releases.count != count { await found(radar) }
            } else if !Task.isCancelled {
                offline = true
            }
            return !offline
        }
        radar.trim(at: now)
        return (radar, offline)
    }

    /// Last track's upload date, or the first on a first read if newer and the last is old,
    /// nil if undated and thrown when offline or throttled so the artist stays due
    func releaseDate(of album: String, firstReadAt now: Date?, locale: ContentLocale? = nil) async throws -> Date? {
        try await releaseDate(of: album, firstReadAt: now, locale: locale, albums: nil, firstTrackDates: nil)
    }

    /// A refresh hands in its caches so collaborators share each lookup
    private func releaseDate(
        of album: String, firstReadAt now: Date?, locale: ContentLocale?,
        albums: CachedReads<String, AlbumDate?>?, firstTrackDates: CachedReads<String, Date?>?
    ) async throws -> Date? {
        let readAlbum: @Sendable () async throws -> AlbumDate? = { try await self.albumDate(of: album, locale: locale) }
        let read = if let albums { try await albums.value(for: album, fetch: readAlbum) } else { try await readAlbum() }
        guard let entry = read else { return nil }
        // A new edition may lead with its new tracks, read only where a first read would drop it
        guard let now, ReleaseRadar.isBeforeWindow(entry.lastDate, at: now), let first = entry.firstTrack else {
            return entry.lastDate
        }
        do {
            let readFirst: @Sendable () async throws -> Date? = { try await self.uploadDate(of: first) }
            let firstDate = if let firstTrackDates {
                try await firstTrackDates.value(for: first, fetch: readFirst)
            } else {
                try await readFirst()
            }
            return max(entry.lastDate, firstDate ?? entry.lastDate)
        } catch {
            try Task.checkCancellation()
            if Self.stopsRadarRefresh(error) { throw error }
            return entry.lastDate
        }
    }

    private static func stopsRadarRefresh(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        guard let error = error as? YTMError else { return false }
        return error.kind == .network || (error.kind == .http && (error.status.map({ $0 == 429 || $0 >= 500 }) ?? true))
    }

    private func albumDate(of album: String, locale: ContentLocale?) async throws -> AlbumDate? {
        do {
            let response = try await innerTube.browse(
                album, authenticated: false, fieldMask: FieldMasks.radarAlbum, locale: locale
            )
            var seen = Set<String>()
            let ids = Renderers.playlistVideoIds(Renderers.trackShelf(in: response)["contents"].elements, seen: &seen).ids
            guard let last = ids.last, let date = try await uploadDate(of: last) else { return nil }
            let first = ids.first.flatMap { $0 != last ? $0 : nil }
            return AlbumDate(lastDate: date, firstTrack: first)
        } catch let error as YTMError where error.kind != .network {
            guard Self.stopsRadarRefresh(error) else { return nil }
            throw YTMError(.network, error.message, status: error.status)
        }
    }

    private func uploadDate(of video: String) async throws -> Date? {
        Self.publishDate(try await innerTube.post(
            "player", body: ["videoId": video], authenticated: false, needsVisitorData: false,
            fieldMask: "microformat.microformatDataRenderer.publishDate", locale: .english
        ))
    }

    /// A time, or a day alone as older answers give
    static func publishDate(_ player: JSON) -> Date? {
        guard let text = player["microformat", "microformatDataRenderer", "publishDate"].string else { return nil }
        return (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle().year().month().day()))
    }
}
