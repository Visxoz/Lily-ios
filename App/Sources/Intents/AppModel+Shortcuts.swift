import Foundation
import Observation
import YTMCore

/// What Home Screen quick actions, Siri and Shortcuts ask of the app
enum AppAction {
    /// An empty phrase opens the field ready to type
    case search(String)
    case downloads, play, pause, playPause, next, previous, likedSongs, shuffleDownloads, likeCurrent
    case sleepTimer(minutes: Int)
    case playlist(PlaylistEntity)
    /// A lily:// link or a Spotlight result
    case link(LinkDestination)

    /// A quick action's type, as `Info.plist` names it
    init?(shortcut type: String) {
        switch type {
        case "search": self = .search("")
        case "downloads": self = .downloads
        case "play": self = .play
        default: return nil
        }
    }
}

extension AppModel {
    /// For quick actions and intents, which live outside SwiftUI's environment
    static let shared = AppModel()

    /// The one way in for quick actions and intents, returning any refusal
    func perform(_ action: AppAction) async -> LocalizedStringResource? {
        pendingActions += 1
        defer { pendingActions -= 1 }
        await restored()
        guard !Task.isCancelled else { return nil }
        switch action {
        case .search(let phrase):
            if sheet != nil { sheet = nil }
            if tab != .search { tab = .search }
            let stack = navigation(for: .search)
            if !stack.routes.isEmpty { stack.routes.removeAll() }
            requestedSearch = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            return nil
        case .downloads:
            if sheet != nil { sheet = nil }
            if tab != .library { tab = .library }
            let stack = navigation(for: .library)
            if stack.routes != [.downloads] { stack.routes = [.downloads] }
            return nil
        case .link(let link):
            open(link)
            return nil
        case .likedSongs:
            guard isSignedIn, case .playlist(let id) = Route.likedSongs else { return "Sign in to Lily to play your liked songs." }
            return await play(playlist: id, title: String(localized: "Liked music"))
        case .playlist(let wanted):
            guard let local = UUID(uuidString: wanted.id) else { return await play(playlist: wanted.id, title: wanted.title) }
            await locals.load()
            guard let tracks = locals.library.playlist(local)?.tracks else { return "This playlist isn't on this phone." }
            guard !tracks.isEmpty else { return "Nothing to play here" }
            guard player.play(tracks) else { return "Every song here is blocked or filtered out" }
            return nil
        case .shuffleDownloads:
            // Nil while the phone is locked, as the index is then unreadable
            guard let tracks = player.downloads.downloadedTracks else { return "Unlock your phone to play your downloads." }
            guard !tracks.isEmpty else { return "Nothing is downloaded in Lily." }
            guard player.play(tracks, shuffle: true) else { return "Every song here is blocked or filtered out" }
            return nil
        case .play: player.setPaused(false)
        case .pause: player.setPaused(true)
        case .playPause: player.togglePlayPause()
        case .next: player.next()
        case .previous: player.previous()
        case .likeCurrent:
            guard isSignedIn else { return "Sign in to change your library." }
            // Rating it again would take the like back
            if let track = player.current, rating(of: track) != .like { rate(track, .like) }
        case .sleepTimer(let minutes):
            // Only over something queued, as the refusal below says
            if player.current != nil { player.setSleepTimer(.at(.now.addingTimeInterval(Double(minutes) * 60))) }
        }
        // Written before the intent ends, as the system then redraws a widget whose button ran it
        await showInWidget()?.value
        // Each does nothing with nothing queued, which only needs saying
        guard player.current == nil else { return nil }
        switch action {
        // These reach a host playing for the whole Jam
        case .play, .pause, .playPause, .next, .previous:
            if player.jam?.hostState != nil { return nil }
        default: break
        }
        return "Nothing is queued in Lily."
    }

    /// On a cold launch, waits for the restored song and recent searches
    private func restored() async {
        guard !isRestored else { return }
        for await restored in Observations({ self.isRestored }) where restored { break }
    }

    /// The account's, as last loaded, and those kept on the phone. `fetching` asks YouTube for the account's if none are saved.
    func playlistEntities(fetching: Bool = false) async -> [PlaylistEntity] {
        await restored()
        await locals.load()
        var cards: [Card] = []
        if isSignedIn {
            if keptPage(.libraryPlaylists) == nil { await seedSaved(.libraryPlaylists) }
            if keptPage(.library) == nil { await seedLibrary() }
            var listed = keptPlaylists
            if listed == nil, fetching { listed = try? await fetchPage(.libraryPlaylists).cards }
            // Liked music has a shortcut of its own
            cards = (listed ?? []).filter { $0.kind == .playlist && $0.route != .likedSongs && !(hidesPodcasts && $0.isPodcast) }
        }
        return cards.map { PlaylistEntity(id: $0.id, title: $0.title) }
            + locals.library.playlists.map { PlaylistEntity(id: $0.id.uuidString, title: $0.title) }
    }

    /// From the newest page that lists them all
    private var keptPlaylists: [Card]? {
        Self.playlistPages.compactMap { route in
            keptPage(route).flatMap { kept in Self.wholePlaylists(kept.page, for: route).map { (cards: $0, at: kept.fetchedAt) } }
        }.max { $0.at < $1.at }?.cards
    }

    /// Tells Siri the names it may hear, once they change. `switching` accounts drops the last one's at once.
    func offerPlaylistsToSiri(switching: Bool = false) {
        Task {
            let listed = await playlistEntities()
            // Not before the account's own are loaded, or Siri would lose them till then
            guard switching || (listed != siriPlaylists && (!isSignedIn || keptPlaylists != nil)) else { return }
            siriPlaylists = listed
            LilyShortcuts.updateAppShortcutParameters()
        }
    }

    /// Awaited so playback starts before the system may suspend a background launch
    private func play(playlist id: String, title: String) async -> LocalizedStringResource? {
        let presented = player.presentations
        await player.play(Card(kind: .playlist, id: id, title: title))
        return player.presentations == presented ? "Lily couldn't play this playlist." : nil
    }

    /// A song plays, a page opens on the tab in view
    func open(_ link: LinkDestination) {
        switch link {
        case .jam(let invite): present(.joinJam(invite))
        case .song(let id, let start): Task { await player.play(songId: id, at: start) }
        case .page(let route): open(route)
        }
    }
}
