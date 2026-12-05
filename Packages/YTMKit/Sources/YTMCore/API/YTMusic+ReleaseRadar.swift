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

    /// Keeps reads made before a cancel, stops when offline
    @concurrent
    public func refreshReleaseRadar(
        _ radar: ReleaseRadar, library: Page?, sorts: [LibraryList: LibrarySort], heard: [Track], at now: Date
    ) async -> (radar: ReleaseRadar, offline: Bool) {
        var radar = radar
        var offline = false
        var library = library
        // Library's artists A to Z would have the same few read first each day, so they are asked for newest first
        if library != nil, radar.readsLeft(at: now) > 0, LibraryList.artists.sortedByYouTube(sorts[.artists, default: .added]) {
            library = (try? await libraryShelf(.artists, [:])).map { Self.cardsPage(nil, Renderers.cards(LibraryList.items($0))) } ?? library
        }
        let due = radar.due(ReleaseRadar.artists(library: library, heard: heard), at: now)
        // nil keeps the artist due next time
        await due.concurrently(ReleaseRadar.readsAtOnce) { artist -> (artist: String, cards: [Card]?)? in
            do {
                return (artist, try await self.latestReleases(of: artist))
            } catch {
                return Task.isCancelled || (error as? YTMError)?.kind == .network ? nil : (artist, nil)
            }
        } take: { read in
            if let read {
                radar.note(read.cards, of: read.artist, at: now)
            } else if !Task.isCancelled {
                offline = true
            }
            return !offline
        }
        radar.trim(at: now)
        return (radar, offline)
    }
}
