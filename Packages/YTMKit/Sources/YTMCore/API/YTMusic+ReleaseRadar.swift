import Foundation

extension YTMusic {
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
        // nil keeps the artist due next time
        await due.concurrently(ReleaseRadar.readsAtOnce) { artist -> (artist: String, cards: [Card]?, released: [String: Date])? in
            do {
                let releases = try await self.latestReleases(of: artist)
                let unseen = Set(before.unseen(releases.map(\.card), of: artist, at: now).map(\.id))
                var released: [String: Date] = [:]
                var past: [AlbumType: Int] = [:]
                for release in releases where unseen.contains(release.card.id) && past[release.type, default: 0] < 2 {
                    let date = try await self.releaseDate(of: release.card.id, firstReadAt: before.known[artist] == nil ? now : nil)
                    released[release.card.id] = date
                    // Each kind lists newest first, so two in a row from before the window end its dating
                    past[release.type] = date.map { ReleaseRadar.isBeforeWindow($0, at: now) } == true ? past[release.type, default: 0] + 1 : 0
                }
                return (artist, releases.map(\.card), released)
            } catch {
                return Task.isCancelled || (error as? YTMError)?.kind == .network ? nil : (artist, nil, [:])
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

    /// When the release's last track went up, as the first is often a single's older upload, or on a first read its first
    /// when newer and the last is before the window, nil should YouTube not say, thrown as offline when throttled or
    /// failing so the refresh stops with the artist still due
    func releaseDate(of album: String, firstReadAt now: Date?) async throws -> Date? {
        do {
            let response = try await innerTube.browse(
                album, authenticated: false, fieldMask: FieldMasks.radarAlbum, locale: innerTube.currentLocale()
            )
            var seen = Set<String>()
            let ids = Renderers.playlistVideoIds(Renderers.trackShelf(in: response)["contents"].array, seen: &seen).ids
            guard let last = ids.last, let date = try await uploadDate(of: last) else { return nil }
            // A new edition may lead with its new tracks, read only where a first read would drop it
            guard let now, ReleaseRadar.isBeforeWindow(date, at: now), let first = ids.first, first != last else { return date }
            return max(date, (try? await uploadDate(of: first)) ?? date)
        } catch let error as YTMError where error.kind != .network {
            guard error.kind == .http, error.status.map({ $0 == 429 || $0 >= 500 }) ?? true else { return nil }
            throw YTMError(.network, error.message, status: error.status)
        }
    }

    private func uploadDate(of video: String) async throws -> Date? {
        Self.publishDate(try await innerTube.post(
            "player", body: ["videoId": video], authenticated: false,
            fieldMask: "microformat.microformatDataRenderer.publishDate", locale: .english
        ))
    }

    /// A time, or a day alone as older answers give
    static func publishDate(_ player: JSON) -> Date? {
        guard let text = player["microformat", "microformatDataRenderer", "publishDate"].string else { return nil }
        return (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle().year().month().day()))
    }
}
