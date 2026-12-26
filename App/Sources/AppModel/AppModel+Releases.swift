import SwiftUI
import YTMCore

extension AppModel {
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
            let fresh = await api.refreshReleaseRadar(radar, library: library, sorts: librarySorts, heard: heard, at: .now) { @MainActor [self] found in
                if generation == accountGeneration, releaseRadar != found { releaseRadar = found }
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
    private static func savedLibraryArtists() async -> LibraryArtists? {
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
}
